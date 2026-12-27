// Runs the whole machine with a user-supplied ROM.
//   system --rom FILE [--ms N] [--io FILE] [--frame FILE.ppm] [--ram MB]
//          [--disk FILE] [--cd FILE] [--scsi0 FILE] [--floppy FILE] [--save FILE] [--load FILE] [--pc FILE] [--from-ms N]
//          [--resets FILE]
// The disk image is read into memory; writes to it are not saved.
// --resets forks a copy of the running machine for each line of FILE,
//     NAME RESET_MS [tick|adb|off AFTER_MS]
// and holds the machine (not power) in reset for 0.1 ms at RESET_MS. AFTER_MS
// from there (it may be negative) Cuda gets what Mac OS switches on: tick, its
// one-second packets with one due now; adb, autopoll and a moving mouse; off,
// the Mac's Shut Down (with AFTER_MS negative; the start then takes 1.5 s).
// Each copy runs --after-ms (260) more and writes its device accesses to
// NAME.io.
// Times count from the CPU's release. --io writes one line per device access
// in the format of the MAME reference's trace, repeats folded.
#include "Vsim_top.h"
#include "storage/sdhost.h"
#include "verilated.h"
#include "verilated_save.h"
#include <chrono>
#include <algorithm>
#include <fstream>
#include <sstream>
#include <sys/wait.h>
#include <unistd.h>
#include <deque>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <string>
#include <vector>

constexpr double MHZ = 75.0;
static std::vector<uint32_t> store(1u << 25), vram(1u << 18);
// The beam's picture, collected on the dot clock.
struct Screen {
    std::vector<uint8_t> now, last;
    unsigned width = 0, x = 0, w = 0;
    bool vs = false, de = false;
    void dot(bool v, bool d, uint8_t r, uint8_t g, uint8_t b) {
        if (d) { now.push_back(r); now.push_back(g); now.push_back(b); ++x; }
        else if (de) { width = x; x = 0; }
        if (v && !vs && !now.empty()) { last.swap(now); now.clear(); w = width; }
        vs = v; de = d;
    }
    void write(const char *name) const {
        if (!w) { fprintf(stderr, "no picture yet\n"); return; }
        FILE *f = fopen(name, "wb");
        fprintf(f, "P6\n%u %zu\n255\n", w, last.size() / 3 / w);
        fwrite(last.data(), 1, last.size(), f);
        fclose(f);
    }
};

static void line_out(const VlWide<8> &w, uint32_t *p) {
    for (int i = 0; i < 8; ++i) p[i] = w[7 - i];
}
struct Port {
    unsigned wait = 0;
    // One access against a word array, n clocks after the request.
    bool step(bool req, bool ack, unsigned latency, unsigned rng) {
        if (!req || ack) { wait = 0; return false; }
        return ++wait >= latency + (rng & 3);
    }
};
template <class T>
static void access(std::vector<uint32_t> &m, uint32_t a, bool we, bool line, unsigned be,
                   const VlWide<8> &w, T &r) {
    if (line) {
        uint32_t *p = &m[a & ~7u];
        if (we) line_out(w, p);
        for (int i = 0; i < 8; ++i) r[7 - i] = p[i];
        return;
    }
    uint32_t mask = 0;
    for (int i = 0; i < 4; ++i) if (be >> i & 1) mask |= 0xffu << 8 * i;
    if (we) m[a] = (m[a] & ~mask) | (w[0] & mask);
    r[0] = m[a];
}

int main(int argc, char **argv) {
    std::map<std::string, std::string> opt;
    for (int i = 1; i + 1 < argc; i += 2) opt[argv[i]] = argv[i + 1];
    auto num = [&](const char *k, double d) { return opt.count(k) ? atof(opt[k].c_str()) : d; };
    FILE *f = fopen(opt["--rom"].c_str(), "rb");
    if (!f) { fprintf(stderr, "--rom FILE is needed\n"); return 2; }
    for (unsigned i = 0; i < 1u << 20; ++i) {
        unsigned char b[4];
        if (fread(b, 1, 4, f) != 4) { fprintf(stderr, "short ROM\n"); return 2; }
        store[i] = b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3];
    }
    fclose(f);

    VerilatedContext ctx;
    Vsim_top t{&ctx};
    uint64_t cycle = 0, released = 0;
    Screen screen;
    double phase = 0;
    // The dot clock is 1209.6 MHz over the divider. Its edges ride on the
    // machine clock's, which costs no extra evaluation below 75 MHz.
    auto tick = [&] {
        t.clk = 0; t.clk_video = 0; t.eval();
        phase += 1209.6 / (t.dot_div < 21 ? 21 : t.dot_div) / MHZ;
        if (phase >= 1) {
            phase -= 1;
            screen.dot(t.vs, t.de, t.r, t.g, t.b);
            t.clk_video = 1;
        }
        t.clk = 1; t.eval(); ++cycle;
    };
    t.ram_size = unsigned(num("--ram", 8)) / 8;
    t.timestamp = 0; t.ps2_key = 0; t.ps2_mouse = 0; t.poke = 0; t.poke_addr = 0; t.poke_data = 0;
    t.power_reset = 1; t.hold_reset = 0; t.mem_ack = 0;
    t.monitor = 0; t.ddr_busy = 0; t.ddr_valid = 0; t.img_mounted = 0; t.sd_ack = 0; t.sd_buff_wr = 0;
    SdHost host(5, 1);
    host.latency_min = 2000; host.latency_max = 6000;
    const char *slots[5] = {"--disk", "--cd", "--scsi0", "--scsi1", "--floppy"};
    for (int i = 0; i < 5; ++i) {
        if (!opt.count(slots[i])) continue;
        FILE *d = fopen(opt[slots[i]].c_str(), "rb");
        if (!d) { fprintf(stderr, "no image for %s\n", slots[i]); return 2; }
        fseek(d, 0, SEEK_END);
        host.image[i].resize(ftell(d));
        rewind(d);
        if (fread(host.image[i].data(), 1, host.image[i].size(), d) != host.image[i].size()) return 2;
        fclose(d);
    }
    auto start = std::chrono::steady_clock::now();
    if (opt.count("--load")) {
        VerilatedRestore s;
        s.open(opt["--load"].c_str());
        s >> t >> cycle >> released;
        s.read(store.data(), store.size() * 4);
        s.read(vram.data(), vram.size() * 4);
        s.close();
    } else {
        for (int i = 0; i < 16; ++i) tick();
        t.power_reset = 0;
        tick();
        t.timestamp = 0x100000000ull | 1766700000;
        for (int i = 0; i < 5; ++i) {
            if (host.image[i].empty()) continue;
            t.img_size = host.image[i].size();
            t.img_mounted = 1 << i; tick(); t.img_mounted = 0; tick();
        }
    }
    FILE *io = opt.count("--io") ? fopen(opt["--io"].c_str(), "w") : nullptr;
    FILE *pcs = opt.count("--pc") ? fopen(opt["--pc"].c_str(), "w") : nullptr;
    const uint64_t length = uint64_t(num("--ms", 5) * 1000 * MHZ);
    const uint64_t pc_from = uint64_t(num("--from-ms", 0) * 1000 * MHZ);
    Port mem;
    // DDR3: bursts queue up, data comes back in order after a latency.
    struct Beat { uint64_t due; uint32_t at; };
    std::deque<Beat> beats;
    uint32_t write_at = 0;
    unsigned write_left = 0;
    auto shot = uint64_t(num("--every-ms", 0) * 1000 * MHZ);
    unsigned rng = 1;
    std::string last;
    uint64_t repeats = 0, retired = 0, begun = cycle, quiet = 0;
    uint32_t last_pc = 0;
    unsigned lost_lines = 0;
    std::map<uint32_t, unsigned> exceptions;
    struct Case { std::string name, kind; uint64_t reset, poke, fork; };
    std::vector<Case> cases;
    const auto at = [&](double ms) { return uint64_t(ms * 1000 * MHZ); };
    if (opt.count("--resets")) {
        std::ifstream in(opt["--resets"]);
        for (std::string text; std::getline(in, text);) {
            std::istringstream s(text);
            Case c; double ms, after = 0;
            if (!(s >> c.name >> ms)) continue;
            s >> c.kind >> after;
            c.reset = at(ms); c.poke = at(ms + after); c.fork = std::min(c.reset, c.poke);
            cases.push_back(c);
        }
        std::sort(cases.begin(), cases.end(), [](const Case &a, const Case &b) { return a.fork < b.fork; });
    }
    size_t next_case = 0;
    const Case *mine = nullptr;         // set in a copy
    unsigned poked = 99;
    bool in_reset = false;
    uint32_t mouse = 0;
    for (;;) {
        if (!t.machine_reset && !released && cycle > 100) {
            released = cycle;
            fprintf(stderr, "CPU released at %.1f ms\n", cycle / MHZ / 1000);
            if (opt.count("--save") && num("--ms", 5) == 0) break;
        }
        if (released && !mine) {
            while (next_case < cases.size() && cycle - released >= cases[next_case].fork) {
                const Case &c = cases[next_case++];
                if (io) fflush(io);
                if (fork() == 0) {
                    mine = &c;
                    io = fopen((c.name + ".io").c_str(), "w");
                    last.clear(); repeats = 0; retired = 0; exceptions.clear();
                    break;
                }
            }
            if (!mine && !cases.empty() && next_case == cases.size()) break;
        }
        if (mine && bool(t.machine_reset) != in_reset) {
            in_reset = t.machine_reset;
            fprintf(stderr, "%s: %.1f ms, reset %s\n", mine->name.c_str(),
                    (cycle - released) / MHZ / 1000, in_reset ? "on" : "off");
        }
        if (mine) {
            const uint64_t now = cycle - released;
            t.hold_reset = now >= mine->reset && now < mine->reset + at(0.1);
            if (now >= mine->reset + at(num("--after-ms", 260))) break;
            if (now == mine->poke && !mine->kind.empty()) poked = 0;
            // tick: A2 bits 4 and 3 (packets on, one due), C3 the mode.
            // adb: A2 bit 7, B3 and B4 the two addresses polled.
            static const uint8_t pokes[2][3][2] = {{{0xC3, 3}, {0xA2, 0x18}, {0, 0}},
                                                   {{0xB3, 0x30}, {0xB4, 0x20}, {0xA2, 0x80}}};
            t.poke = 0;
            if (mine->kind == "off") {
                // Address 0 puts the power-off command into Cuda's main loop
                // or, at the reset, takes it out.
                poked = 99;
                t.poke = now == mine->poke || now == mine->reset;
                t.poke_addr = 0;
                t.poke_data = now == mine->poke;
            }
            if (poked < 3) {
                const uint8_t *p = pokes[mine->kind == "adb"][poked++];
                t.poke = p[0] != 0; t.poke_addr = p[0];
                t.poke_data = p[0] == 0xA2 ? p[1] | (t.cuda_flags & 0xff) : p[1];
            }
            if (mine->kind == "adb" && now >= mine->poke && now % at(10) == 0) {
                mouse ^= 1u << 24;
                t.ps2_mouse = (mouse & 1u << 24) | 5 << 16 | 5 << 8 | 8;
            }
        } else if (released && cases.empty() && cycle - released >= length) break;
        if (cycle > 200'000'000 && !released) { fprintf(stderr, "no release\n"); return 1; }
        rng = rng * 1103515245 + 12345;
        const bool m = mem.step(t.mem_req, t.mem_ack, 12, rng >> 16);
        if (m) access(store, t.mem_addr, t.mem_we, t.mem_line, t.mem_be, t.mem_wdata, t.mem_rdata);
        const uint32_t da = (t.ddr_addr & 0x1ffff) * 2;
        if (t.ddr_rd) {
            uint64_t due = cycle + 20 + (rng >> 20 & 15);
            for (unsigned i = 0; i < t.ddr_burst; ++i) beats.push_back({due + i, (da + 2 * i) & 0x3ffff});
        }
        if (t.ddr_we) {
            if (!write_left) { write_at = da; write_left = t.ddr_burst; }
            // Stored as the chip's little-endian doublewords, low word first.
            for (int i = 0; i < 8; ++i)
                if (t.ddr_be >> i & 1)
                    reinterpret_cast<uint8_t *>(&vram[write_at])[i] = t.ddr_din >> 8 * i;
            write_at = (write_at + 2) & 0x3ffff; --write_left;
        }
        const bool dv = !beats.empty() && beats.front().due <= cycle;
        uint64_t dq = 0;
        if (dv) { dq = vram[beats.front().at] | uint64_t(vram[beats.front().at + 1]) << 32; beats.pop_front(); }
        host.tick([&](int i) {
            if (i == 4) return SdHost::Req{bool(t.sd_rd >> 4 & 1), bool(t.sd_wr >> 4 & 1), t.fd_lba, 1u, t.fd_buff_din};
            return SdHost::Req{bool(t.sd_rd >> i & 1), bool(t.sd_wr >> i & 1), t.sd_lba[i],
                               t.sd_blk_cnt[i] + 1u, t.sd_buff_din[i]};
        });
        if (shot && released && (cycle - released) % shot == shot - 1) {
            char n[200];
            snprintf(n, sizeof n, "%s.%05u.ppm", opt["--frame"].c_str(), unsigned((cycle - released) / 1000 / MHZ));
            screen.write(n);
        }
        const double sec = released ? (cycle - released) / MHZ / 1e6 : 0;
        if (t.io_done || t.unmapped) {
            char b[96];
            uint32_t mask = 0;
            for (int i = 0; i < 4; ++i) if (t.io_be >> i & 1) mask |= 0xffu << 8 * i;
            snprintf(b, sizeof b, "%c %08x %08x %08x%s", t.io_we ? 'W' : 'R', t.io_addr,
                     t.io_data & mask, mask, t.unmapped ? " unmapped" : t.io_err ? " error" : "");
            if (last == b) ++repeats;
            else if (io) {
                if (repeats) fprintf(io, "  x%llu\n", (unsigned long long)repeats + 1);
                repeats = 0; last = b;
                fprintf(io, "%.7f %08x %s\n", sec, last_pc, b);
            }
        }
        if (t.exc) {
            ++exceptions[t.pc];
            if (pcs && cycle - released >= pc_from)
                fprintf(pcs, "exception, srr0 now %08x srr1 %08x\n", t.srr0, t.srr1);
        }
        if (t.retire) {
            ++retired;
            quiet = 0;
            last_pc = t.pc;
            if (pcs && cycle - released >= pc_from && lost_lines < 20'000'000) {
                fprintf(pcs, "%08x %08x\n", t.pc, t.insn);
                ++lost_lines;
            }
        } else if (released && !t.machine_reset && ++quiet > 1'000'000) {
            fprintf(stderr, "nothing retired for 1M cycles, last %08x, debug %08x, bus %08x\n",
                    last_pc, t.debug, t.io_addr);
            break;
        }
        tick();
        t.mem_ack = m;
        t.ddr_valid = dv; if (dv) t.ddr_dout = dq;
        t.sd_ack = host.out.ack; t.sd_buff_addr = host.out.addr;
        t.sd_buff_dout = host.out.dout; t.sd_buff_wr = host.out.wr;
    }
    if (mine) fprintf(stderr, "%s: Cuda at %04x, flags %02x, TREQ %u. ", mine->name.c_str(), unsigned(t.cuda_addr),
                      unsigned(t.cuda_flags & 0xff), unsigned(t.cuda_flags >> 8));
    const double wall = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
    fprintf(stderr, "%.1f ms, %llu instructions, last pc %08x, msr %08x, %.2f Mcycles/s\n",
            released ? (cycle - released) / MHZ / 1000 : 0.0, (unsigned long long)retired, last_pc,
            t.msr, (cycle - begun) / wall / 1e6);
    if (io) fclose(io);
    if (pcs) fclose(pcs);
    if (mine) { fflush(nullptr); _exit(0); }
    while (wait(nullptr) > 0) {}
    if (opt.count("--save")) {
        VerilatedSave s;
        s.open(opt["--save"].c_str());
        s << t << cycle << released;
        s.write(store.data(), store.size() * 4);
        s.write(vram.data(), vram.size() * 4);
        s.close();
    }
    if (opt.count("--frame")) screen.write((opt["--frame"] + ".ppm").c_str());
    return 0;
}
