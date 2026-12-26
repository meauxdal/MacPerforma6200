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

struct I2cTrace {
    bool active = false;
    bool all_acked = true;
    unsigned bits = 0, byte = 0;
    std::vector<unsigned> acked;

    bool step(Run &run, unsigned cycle, bool scl, bool sda, bool next_scl, bool next_sda) {
        if (scl && next_scl && sda != next_sda) {
            if (!next_sda) {
                active = true;
                all_acked = true;
                bits = byte = 0;
                acked.clear();
            } else if (active) {
                active = false;
                return all_acked && acked.size() == 3 && acked[0] == 0xde;
            }
        } else if (active && !scl && next_scl) {
            if (bits == 8) {
                run.log(cycle, "DFAC I2C byte=%02x ACK=%u", byte, unsigned(!next_sda));
                if (next_sda) all_acked = false;
                else acked.push_back(byte);
                bits = byte = 0;
            } else {
                byte = (byte << 1) | unsigned(next_sda);
                ++bits;
            }
        }
        return false;
    }
};

static Run simulate(const Words &rom, bool synthetic, bool through_delay, bool cuda,
                    bool cuda_sync = false, bool irq_test = false, bool cuda_dfac = false) {
    Vreset_top t;
    Run r;
    Words ram(8u << 18);
    Diagnostics diag;
    unsigned stores = 0;
    bool via_store = false, via_probe = false;
    unsigned via_wait = 0, via1_writes = 0, delay_reads = 0;
    bool via2_probe = false, in_delay = false, delay_done = false, tack = false;
    bool cuda_input_mode = false, cuda_sr_read = false, cuda_treq_fell = false;
    bool cuda_treq_read = false, cuda_sr_finished = false, cuda_ifr_set = false;
    bool cuda_ifr_read = false;
    unsigned cuda_edges = 0, cuda_byte = 0;
    bool first_shift = false, second_tack = false, second_treq = false, saw_irq = false;
    bool irq_level_read = false, irq_pending_read = false;
    bool synced = false, dfac_write = false, return_started = false, reply_finished = false;
    unsigned reply_edges = 0, reply_byte = 0;
    I2cTrace i2c;
    const bool long_run = through_delay || cuda;
    t.cuda_enable = cuda;
    t.cuda_power_reset = 1;
    t.cuda_warming = 0;
    t.bus_ready = t.bus_error = t.tb_tick = 0;
    t.bus_rdata = 0;
    t.reset = 1;
    for (int i = 0; i < 8; ++i) {
        t.clk = 0; t.eval();
        t.clk = 1; t.eval();
    }
    t.cuda_power_reset = 0;
    if (cuda) {
        t.cuda_warming = 1;
        // PC3 is pulled high while Cuda is in reset. Qualify the release
        // by observing firmware drive it low first.
        bool held_host = false;
        bool released_host = false;
        // Blank PRAM and the firmware's power-on delay take about 99M
        // fabric cycles at 75 MHz.
        for (unsigned c = 0; c < 105'000'000; ++c) {
            t.clk = 0; t.eval();
            t.clk = 1; t.eval();
            if (!t.cuda_host_reset_n) held_host = true;
            if (held_host && t.cuda_host_reset_n) {
                r.log(c, "Cuda released host reset, TREQ=%u", unsigned(t.cuda_treq));
                std::fprintf(stderr, "Cuda released host reset at cycle %u, TREQ=%u\n",
                             c, unsigned(t.cuda_treq));
                released_host = true;
                break;
            }
        }
        if (!released_host) {
            r.stop = "Cuda host reset release timeout";
            t.final();
            return r;
        }
        t.cuda_warming = 0;
    }
    t.reset = 0;
    for (unsigned c = 0; c < (cuda_dfac ? 9000000u : long_run ? 8600000u : 100000u); ++c) {
        t.clk = 0;
        t.tb_tick = (c % 8 == 7); // provisional bus/4
        t.bus_ready = t.bus_error = 0;
        t.eval();
        const bool overlay = t.overlay;
        const uint32_t addr = t.bus_addr;
        if (t.bus_valid) {
            const unsigned index = addr >> 2;
            t.bus_ready = c % 3 != 0;
            if (t.via_selected) {
                t.bus_ready = t.via_ready;
                t.bus_rdata = t.via_rdata;
                t.bus_error = t.via_error;
                if (!t.bus_ready) ++via_wait;
                else if (!via_probe && !irq_test) {
                    via_probe = via_store && !overlay && via_wait && addr == 0x50f01e00 &&
                                t.bus_we && t.bus_be == 8 && (t.bus_wdata >> 24) == 0x20 &&
                                !t.via_error && t.via_pa == 0x20;
                    if (!via_probe) {
                        r.stop = "unexpected first VIA1 access";
                        break;
                    }
                }
                if (t.bus_ready && !t.bus_error) {
                    if (!(addr & 0x2000) && t.bus_we) ++via1_writes;
                    if (addr == 0x50f03e00 && !t.bus_we && !via2_probe)
                        via2_probe = via_probe && via1_writes == 10 && t.bus_rdata == 0xffffffff;
                    if (in_delay && addr == 0x50f00000 && !t.bus_we) ++delay_reads;
                    if (synced && addr == 0x50f01400)
                        r.log(c, "DFAC VIA SR %c %02x", t.bus_we ? 'W' : 'R',
                              (t.bus_we ? t.bus_wdata : t.bus_rdata) >> 24);
                    if (dfac_write && !return_started && t.bus_we && t.bus_be == 8 &&
                        addr == 0x50f00000 && !(t.bus_wdata & 0x10000000)) {
                        return_started = true;
                        r.log(c, "DFAC return start ORB=%02x", t.bus_wdata >> 24);
                    }
                    if (cuda && t.bus_be == 8) {
                        if (addr == 0x50f01600 && t.bus_we)
                            cuda_input_mode = ((t.bus_wdata >> 24) & 0x1c) == 0x0c;
                        if (addr == 0x50f01400 && !t.bus_we && delay_done && !tack)
                            cuda_sr_read = true;
                        if (addr == 0x50f00000 && !t.bus_we && cuda_treq_fell &&
                            !(t.bus_rdata & 0x08000000)) cuda_treq_read = true;
                        if (addr == 0x50f01a00 && !t.bus_we && cuda_ifr_set &&
                            (t.bus_rdata & 0x04000000)) cuda_ifr_read = true;
                    }
                    if (cuda_sync && first_shift && !second_tack && addr == 0x50f00000 &&
                        t.bus_we && t.bus_be == 8 && (t.bus_wdata >> 24) == 0xf0) {
                        second_tack = true;
                        cuda_edges = cuda_byte = 0;
                        cuda_sr_finished = cuda_ifr_set = cuda_ifr_read = false;
                        r.log(c, "%s", "Cuda host F0");
                    }
                    if (second_tack && !t.bus_we && addr == 0x50f01a00 && t.bus_be == 15 &&
                        cuda_ifr_set && (t.bus_rdata & 0x04000000)) cuda_ifr_read = true;
                    if (delay_done && !tack && addr == 0x50f00000 && t.bus_we &&
                        t.bus_be == 8 && (t.bus_wdata >> 24) == 0xe8) {
                        tack = true;
                        if (cuda) {
                            r.log(c, "Cuda host E8 TREQ=%u SR active=%u IFR2=%u",
                                  unsigned(t.cuda_treq), unsigned(t.via_sr_active),
                                  unsigned(t.via_sr_irq));
                            if (!cuda_input_mode || !cuda_sr_read || !t.cuda_treq ||
                                !t.via_sr_active || t.via_sr_irq) {
                                r.stop = "unexpected Cuda handshake state at E8";
                                break;
                            }
                        }
                    }
                }
            }
            else if (t.irq_selected) {
                t.bus_ready = 1;
                t.bus_rdata = t.irq_rdata;
            }
            else if (t.bus_rom) t.bus_rdata = rom[index & (rom_words - 1)];
            else if (t.bus_ram) t.bus_rdata = ram.at(index);
            else if (t.bus_ready) {
                t.bus_error = !diag.access(addr, t.bus_we, t.bus_be, t.bus_wdata, t.bus_rdata);
            }
            else t.bus_rdata = 0;
            t.eval();
            if (!t.via_selected || t.bus_ready) {
                r.log(c, "%s %c addr=%08x be=%x data=%08x line=%u ready=%u error=%u",
                      t.bus_rom ? "ROM" : t.bus_ram ? "RAM" : "device", t.bus_we ? 'W' : 'R',
                      addr, unsigned(t.bus_be), t.bus_we ? t.bus_wdata : t.bus_rdata,
                      unsigned(t.bus_line), unsigned(t.bus_ready), unsigned(t.bus_error));
            }
            if (t.bus_ready && t.bus_ram && t.bus_we) {
                ++stores;
                for (unsigned b = 0; b < 4; ++b) {
                    if (!(t.bus_be & (1u << b))) continue;
                    uint32_t mask = 0xffu << (8 * b);
                    ram[index] = (ram[index] & ~mask) | (t.bus_wdata & mask);
                }
            }
        }
        const bool treq = t.cuda_treq;
        const bool cb1 = t.cuda_cb1;
        const bool sr_active = t.via_sr_active;
        const bool sr_irq = t.via_sr_irq;
        const bool scl = t.cuda_i2c_scl;
        const bool sda = t.cuda_i2c_sda;
        t.clk = 1; t.eval();
        if (synced && i2c.step(r, c, scl, sda, t.cuda_i2c_scl, t.cuda_i2c_sda)) {
            dfac_write = (i2c.acked[1] == 0x0c && i2c.acked[2] == 0x00);
            r.log(c, "DFAC I2C write register=%02x data=%02x", i2c.acked[1], i2c.acked[2]);
        }
        if (return_started && cuda_input_mode && !reply_finished) {
            if (!cb1 && t.cuda_cb1) {
                ++reply_edges;
                reply_byte = ((reply_byte << 1) | unsigned(t.cuda_cb2)) & 0xff;
            }
            if (sr_active && !t.via_sr_active) {
                reply_finished = reply_edges == 8 && t.via_sr_data == reply_byte;
                r.log(c, "DFAC return shift: CB1 edges=%u CB2=%02x SR=%02x",
                      reply_edges, reply_byte, unsigned(t.via_sr_data));
                if (!reply_finished) {
                    r.stop = "DFAC return shift mismatch";
                    break;
                }
            }
        }
        if (!synced && second_tack && !treq && t.cuda_treq) {
            second_treq = true;
            r.log(c, "%s", "Cuda TREQ rose");
        }
        if (cuda && tack && !cuda_ifr_set && (!first_shift || second_tack)) {
            if (treq && !t.cuda_treq && !cuda_treq_fell) {
                cuda_treq_fell = true;
                r.log(c, "%s", "Cuda TREQ fell");
            }
            if (cuda_treq_fell && !cb1 && t.cuda_cb1 && !cuda_sr_finished) {
                ++cuda_edges;
                cuda_byte = ((cuda_byte << 1) | unsigned(t.cuda_cb2)) & 0xff;
                r.log(c, "Cuda CB1 rising edge %u CB2=%u", cuda_edges, unsigned(t.cuda_cb2));
            }
            if (sr_active && !t.via_sr_active) {
                r.log(c, "VIA1 SR finished after %u Cuda CB1 rising edges, CB2=%02x SR=%02x",
                      cuda_edges, cuda_byte, unsigned(t.via_sr_data));
                if (cuda_edges != 8 || t.via_sr_data != cuda_byte) {
                    r.stop = "VIA1 SR did not capture the Cuda byte";
                    break;
                }
                cuda_sr_finished = true;
            }
            if (!sr_irq && t.via_sr_irq) {
                r.log(c, "%s", "VIA1 IFR2 set");
                if (!cuda_sr_finished) {
                    r.stop = "VIA1 IFR2 set before Cuda shift completed";
                    break;
                }
                cuda_ifr_set = true;
            }
        }
        if (overlay != t.overlay) r.log(c, "overlay=%u", unsigned(t.overlay));
        if (t.exception) {
            r.log(c, "exception SRR0=%08x SRR1=%08x MSR=%08x", t.srr0, t.srr1, t.msr);
            if (!irq_test || saw_irq || !t.ext_irq || !(t.srr1 & 0x8000)) {
                r.stop = "unexpected exception";
                break;
            }
            saw_irq = true;
        }
        if (t.fault) {
            r.log(c, "fault addr=%08x we=%u be=%x line=%u", t.mem_addr << 2,
                  unsigned(t.mem_we), unsigned(t.mem_be), unsigned(t.mem_line));
            r.stop = "unsupported transaction";
            break;
        }
        if (!t.trace_valid || !t.trace_last) continue;
        r.log(c, "retire pc=%08x insn=%08x", t.trace_pc, t.trace_insn);
        if (t.trace_pc == 0x40304728 && t.trace_insn == 0x98681e00) via_store = true;
        if (t.trace_pc == 0x40304e94) in_delay = true;
        if (in_delay && t.trace_pc == 0x40304ea0) {
            in_delay = false;
            delay_done = delay_reads == 83 * 1024;
            r.log(c, "delay reads=%u via2=%u", delay_reads, unsigned(via2_probe));
        }
        // The real reset vector branches over one word. Check the first
        // four retired instructions independently against image offsets.
        const unsigned offset = r.retired + (!synthetic && r.retired != 0);
        if (!irq_test && (synthetic || r.retired < 4) &&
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
        if (irq_test && t.trace_pc == 0xfff00510) {
            r.stop = "PPC external interrupt vector";
            r.ok = saw_irq && irq_level_read && irq_pending_read && !t.ext_irq && t.trace_reg_we &&
                   t.trace_reg_idx == 8 && t.trace_reg_val == 0;
            break;
        }
        if (irq_test && t.trace_pc == 0xfff00504)
            irq_level_read = t.trace_reg_we && t.trace_reg_idx == 6 && t.trace_reg_val == 6;
        if (irq_test && t.trace_pc == 0xfff00508)
            irq_pending_read = t.trace_reg_we && t.trace_reg_idx == 7 && t.trace_reg_val == 1;
        if (!synthetic && !long_run && t.trace_pc == 0x40304e98) {
            r.stop = "VIA initialization";
            r.ok = via2_probe && delay_reads == 1 && t.trace_reg_we &&
                   t.trace_reg_idx == 6 && t.trace_reg_val == 0xf8;
            break;
        }
        if (through_delay && t.trace_pc == 0x40304998) {
            r.stop = "Cuda TACK low";
            r.ok = via2_probe && delay_done && tack && t.trace_reg_we &&
                   t.trace_reg_idx == 5 && t.trace_reg_val == 0xe8;
            break;
        }
        if (cuda && !first_shift && cuda_ifr_read && t.trace_pc == 0x403049b4) {
            first_shift = via2_probe && delay_done && cuda_treq_read && t.trace_reg_we &&
                          t.trace_reg_idx == 5 && (t.trace_reg_val & 0x04);
            if (!cuda_sync || !first_shift) {
                r.stop = "Cuda TREQ low and VIA1 shift complete";
                r.ok = first_shift;
                break;
            }
        }
        if (cuda_sync && !synced && t.trace_pc == 0x40304a30) {
            r.stop = "Cuda startup synchronization returned success";
            r.ok = first_shift && second_treq && cuda_sr_finished && cuda_ifr_read;
            if (!cuda_dfac || !r.ok) break;
            synced = true;
            r.ok = false;
            r.stop = "DFAC reply not confirmed";
        }
        if (dfac_write && t.trace_pc == 0x40304d90) {
            r.stop = "DFAC write acknowledged and Cuda return byte sampled";
            r.ok = reply_finished && t.trace_reg_we &&
                   t.trace_reg_idx == 10 && t.trace_reg_val == reply_byte;
            break;
        }
        if (r.retired >= (cuda_dfac ? 200000u : long_run ? 180000u : 1024u)) {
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
    const bool through_delay = argc == 3 && std::string(argv[2]) == "--through-delay";
    const bool cuda_dfac = argc == 3 && std::string(argv[2]) == "--cuda-dfac";
    const bool cuda_sync = cuda_dfac || (argc == 3 && std::string(argv[2]) == "--cuda-sync");
    const bool cuda = cuda_sync || (argc == 3 && std::string(argv[2]) == "--cuda-checkpoint");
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
        if ((argc != 2 && !through_delay && !cuda) ||
            !input.read(reinterpret_cast<char *>(bytes.data()), bytes.size()) ||
            input.peek() != EOF) {
            std::fprintf(stderr, "Expected one 4 MiB ROM image\n");
            return 2;
        }
        for (size_t i = 0; i < bytes.size(); ++i)
            rom[i / 4] = (rom[i / 4] << 8) | bytes[i];
    }
    const Run a = simulate(rom, synthetic, through_delay, cuda, cuda_sync, false, cuda_dfac);
    const Run b = simulate(rom, synthetic, through_delay, cuda, cuda_sync, false, cuda_dfac);
    bool same = a.events == b.events && a.stop == b.stop && a.retired == b.retired;
    for (size_t i = 0; i < a.events.size(); ++i)
        if (i < 16 || i + 64 >= a.events.size() ||
            (i < 2500 && a.events[i].find(" device ") != std::string::npos) ||
            a.events[i].find(" delay ") != std::string::npos ||
            a.events[i].find(" overlay=") != std::string::npos ||
            a.events[i].find(" Cuda ") != std::string::npos ||
            a.events[i].find(" DFAC ") != std::string::npos ||
            a.events[i].find(" VIA1 ") != std::string::npos)
            std::puts(a.events[i].c_str());
    std::printf("%s stop=%s retired=%u repeat=%s\n", synthetic ? "synthetic" : "firmware",
                a.stop.c_str(), a.retired, same ? "identical" : "different");
    if (!same || !a.ok || !b.ok) return 1;
    if (synthetic) {
        const uint32_t irq_program[] = {
            0x3c8050f0, 0x38a000c0, 0x98a41c00, // enable VIA1 T1 interrupt
            0x38a00002, 0x98a40800, 0x38a00000, 0x98a40a00, // start T1
            0x7c6000a6, 0x60638000, 0x7c600124, 0x4c00012c, // set MSR[EE]
            0x48000000
        };
        const uint32_t handler[] = {
            0x3c805300, 0x88c40027, 0x88e4001f, // read inverted IPL and pending
            0x98a4001f, 0x8904001f, 0x48000000  // acknowledge and read pending back
        };
        std::copy(std::begin(irq_program), std::end(irq_program), rom.begin() + reset_word);
        std::copy(std::begin(handler), std::end(handler), rom.begin() + reset_word + 0x100);
        const Run irq = simulate(rom, false, false, false, false, true);
        for (const auto &event : irq.events) std::puts(event.c_str());
        std::printf("VIA1 IRQ %s: %s\n", irq.ok ? "PASS" : "FAIL", irq.stop.c_str());
        if (!irq.ok) return 1;
    }
    return 0;
}
