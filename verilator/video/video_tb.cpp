// Self-checking bench for the video subsystem. One test per run:
//   regs | i2c | vram SEED | reset SEED | frame TIMING DEPTH WINDOW SEED
// WINDOW is 0 for none, else a video-in window of that kind (1 to 4).
// The frame model is written from the behaviour of MAME's valkyrie.cpp.
#include "Vvideo_tb.h"
#include "verilated.h"
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <random>
#include <string>
#include <vector>

using u8 = uint8_t; using u16 = uint16_t; using u32 = uint32_t; using u64 = uint64_t;
static Vvideo_tb *t;
static std::mt19937_64 rng;
static u32 rnd(u32 n) { return u32(rng() % n); }

[[noreturn]] static void fail(const char *f, ...) {
    va_list a; va_start(a, f);
    printf("FAIL: "); vprintf(f, a); printf("\n");
    exit(1);
}
#define CHECK(got, want, ...) do { u64 g_ = u64(got), w_ = u64(want); if (g_ != w_) { \
    printf(__VA_ARGS__); fail(" got %llx want %llx (line %d)", (unsigned long long)g_, \
    (unsigned long long)w_, __LINE__); } } while (0)

// ------------------------------------------------------------------- DDR3
constexpr u32 BASE = 0x05000000, WORDS = 1 << 17;
static u64 ddr[WORDS];
static u64 clocks;
struct Read { u32 at; int left; u64 when; };
static struct {
    std::deque<Read> reads;
    int write_left = 0; u32 write_at = 0;
    bool held = false; u64 held_addr = 0, held_din = 0; u32 held_rest = 0;
    int busy_for = 0, hard = 0;
    u64 last_done = 0, beats_read = 0, beats_written = 0, spikes = 0;
} mem;

// hard: 0 calm, 1 busy and slow with 2 us holes, as the HPS can be
static void ddr_edge() {
    bool rd = t->ddr_rd, we = t->ddr_we, busy = t->ddr_busy;
    if (rd && we) fail("DDR3 read and write together");
    u32 rest = t->ddr_burst | t->ddr_be << 8 | rd << 16 | we << 17;
    if (mem.held && (mem.held_addr != t->ddr_addr || (we && mem.held_din != t->ddr_din) ||
                     (we ? mem.held_rest != rest : (mem.held_rest ^ rest) & ~0xff00u)))
        fail("DDR3 request changed while waiting");
    mem.held = (rd || we) && busy;
    mem.held_addr = t->ddr_addr; mem.held_din = t->ddr_din; mem.held_rest = rest;
    if ((rd || we) && !busy) {
        u32 at = t->ddr_addr - BASE;
        if (we && mem.write_left) {
            at = mem.write_at;
        } else {
            if (at >= WORDS || at + t->ddr_burst > WORDS || !t->ddr_burst)
                fail("DDR3 address %x burst %d", t->ddr_addr, t->ddr_burst);
            if (we) { mem.write_left = t->ddr_burst; mem.write_at = at; }
        }
        if (rd) {
            if (mem.write_left) fail("DDR3 read inside a write burst");
            u64 delay = 12 + rnd(mem.hard ? 40 : 8);
            if (mem.hard && rnd(60) == 0) { delay += 150; mem.spikes++; }
            mem.reads.push_back({at, t->ddr_burst, clocks + delay});
            if (mem.reads.size() > 4) fail("more than four DDR3 reads in flight");
        }
        if (we) {
            for (int i = 0; i < 8; i++) if (t->ddr_be >> i & 1) {
                u64 mask = 0xffull << 8 * i;
                ddr[at] = (ddr[at] & ~mask) | (t->ddr_din & mask);
            }
            mem.write_at = at + 1; mem.write_left--; mem.beats_written++;
        }
    }
}
static void ddr_drive() {
    t->ddr_valid = 0; t->ddr_dout = rng();
    if (!mem.reads.empty() && clocks >= mem.reads.front().when &&
        !(mem.hard && rnd(4) == 0)) {
        Read &r = mem.reads.front();
        t->ddr_valid = 1; t->ddr_dout = ddr[r.at++]; mem.beats_read++;
        if (!--r.left) mem.reads.pop_front();
    }
    if (mem.busy_for) mem.busy_for--;
    else if (mem.hard && rnd(300) == 0) mem.busy_for = 20 + rnd(60);
    t->ddr_busy = mem.busy_for || rnd(mem.hard ? 3 : 10) == 0;
}

// -------------------------------------------------------- frame buffer CPU
static u8 vram[1 << 20];
static u8 ddr_byte(u32 a) { int k = a & 7; return u8(ddr[a >> 3] >> (k < 4 ? 24 - 8 * k : 56 - 8 * (k - 4))); }
static u32 word(u32 a) { return vram[a] << 24 | vram[a + 1] << 16 | vram[a + 2] << 8 | vram[a + 3]; }
static void memories_agree() {
    for (u32 a = 0; a < sizeof vram; a++)
        if (ddr_byte(a) != vram[a]) fail("DDR3 byte %05x is %02x, want %02x", a, ddr_byte(a), vram[a]);
}
static struct {
    bool on = false, active = false, same = false, wedge = false;
    u32 at = 0, be = 0; bool we = false, line = false; u32 window = 0;
    u32 walk = 0; int mode = 0, run = 0; u64 since = 0, worst = 0;
    u64 reads = 0, writes = 0, total_read = 0, total_write = 0;
    std::function<void()> next;
} cpu;

static u32 vin_byte(u32 off) {          // F9300000 + off to a VRAM address
    return (off & 0x40000 ? 0xc0000 : 0x97800) + (off >> 10 & 0xff) * 640 + (off & 0x3fc);
}
static void cpu_start(u32 at, bool we, bool line, u32 be, int window, const u32 *data) {
    u32 off = at;
    if (window) at = vin_byte(off & 0x7fffc);
    if (line) at &= ~31u;
    cpu.active = true; cpu.at = at; cpu.we = we; cpu.line = line; cpu.be = be; cpu.since = clocks;
    t->vram_req = 1; t->vram_we = we; t->vram_line = line; t->vram_vin = window;
    t->vram_addr = (off & 0xffffc) >> 2; t->vram_be = line ? 15 : be;
    for (int i = 0; i < 8; i++) t->vram_wdata[i] = u32(rng());
    if (!we) return;
    if (line) for (int i = 0; i < 8; i++) t->vram_wdata[7 - i] = data[i];
    else t->vram_wdata[0] = data[0];
    for (int i = 0; i < (line ? 8 : 1); i++) for (int k = 0; k < 4; k++)
        if (line || be >> (3 - k) & 1) vram[at + 4 * i + k] = u8(data[i] >> (24 - 8 * k));
}
static void cpu_edge() {
    if (!t->vram_ack) {
        if (cpu.active && clocks - cpu.since > 20000) fail("frame buffer access never ended");
        return;
    }
    if (!cpu.active) fail("acknowledge without a request");
    u64 took = clocks - cpu.since;
    if (took > cpu.worst) cpu.worst = took;
    if (cpu.we) { cpu.writes++; cpu.total_write += took; }
    else {
        cpu.reads++; cpu.total_read += took;
        if (cpu.line) for (int i = 0; i < 8; i++)
            CHECK(t->vram_rdata[7 - i], word(cpu.at + 4 * i), "line read %05x word %d:", cpu.at, i);
        else CHECK(t->vram_rdata[0], word(cpu.at), "read %05x:", cpu.at);
    }
    cpu.active = false;
}
// Mixes of runs: copies, fills, read-modify-writes, line traffic, noise
static void cpu_drive() {
    if (cpu.active) return;
    t->vram_req = 0;
    if (!cpu.on || (cpu.run == 0 && rnd(4) == 0)) return;
    if (cpu.run == 0) { cpu.run = 1 + rnd(80); cpu.mode = rnd(7); cpu.walk = rnd(1 << 20) & ~3u;
                        if (rnd(3) == 0) cpu.walk = 0x20000 + (cpu.walk & 0x1ffc); }
    cpu.run--;
    u32 data[8]; for (u32 &d : data) d = u32(rng());
    u32 at = cpu.walk, be = 15; bool we = false, line = false, window = false;
    switch (cpu.mode) {
        case 0: we = true; cpu.walk += 4; break;
        case 1: cpu.walk += 4; break;
        case 2: we = cpu.run & 1; if (we) be = 1 + rnd(15); else cpu.walk += 4; break;
        case 3: line = true; we = cpu.run & 1; cpu.walk += 16; break;
        case 4: we = true; be = 1 + rnd(15); at = rnd(1 << 20) & ~3u; break;
        case 5: we = rnd(2); line = rnd(2); at = 0x20000 + (rnd(1 << 14) & ~3u); break;
        case 6: window = true; we = rnd(2); line = rnd(3) == 0; at = rnd(1 << 19) & 0x7fffc;
                if (vin_byte(at) >= (1 << 20) - 32) at &= 0x3fffc; break;
    }
    cpu.walk &= 0xffffc; at &= 0xffffc;
    if (cpu.same) {                     // write what is there already
        u32 a = window ? vin_byte(at) : at;
        if (line) a &= ~31u;
        for (int i = 0; i < (line ? 8 : 1); i++) data[i] = word(a + 4 * i);
    }
    cpu_start(at, we, line, be, window, data);
}

// ------------------------------------------------------------------- video
struct Mode { int code, w, h, hfp, hs, htot, vfp, vs, vtot, stride, div; };
static const Mode modes[] = {
    {2, 512, 384, 16, 32, 640, 1, 3, 407, 64, 77},
    {6, 640, 480, 64, 64, 864, 3, 3, 525, 80, 40},
    {9, 832, 624, 32, 64, 1152, 1, 3, 667, 104, 21},
    {11, 640, 480, 16, 96, 800, 10, 2, 525, 80, 47},
    {12, 800, 600, 40, 128, 1056, 1, 4, 628, 104, 30},
    {13, 800, 600, 56, 120, 1040, 37, 6, 666, 104, 24}};
static struct {
    std::vector<u32> px, frame; int w = 0, h = 0, row = 0, frames = 0;
    bool hs = false, vs = false, de = false;
    u64 dots = 0, hs_rise = 0, de_fall = 0, hs_fall = 0, vs_rise = 0, vs_fall = 0, last_de = 0;
    int htot = 0, hfp = 0, hsw = 0, hbp = 0; u64 vtot = 0, vsw = 0, vfp = 0; bool bad = false, ragged = false;
} scr;
static void video_edge() {
    if (++scr.dots < 20) return;        // the pipe fills
    bool hs = t->hs, vs = t->vs, de = t->de;
    if (de != !(t->hblank || t->vblank) && !t->moving) fail("de against blanking");
    if (de) { scr.px.push_back(t->r << 16 | t->g << 8 | t->b); scr.row++; }
    else if (t->r | t->g | t->b) fail("colour in blanking");
    if (de && !scr.de) scr.hbp = int(scr.dots - scr.hs_fall);
    if (!de && scr.de) {
        if (scr.h && scr.row != scr.w) scr.bad = true;
        scr.w = scr.row; scr.row = 0; scr.h++; scr.de_fall = scr.dots;
    }
    if (hs && !scr.hs) { if (scr.de_fall > scr.hs_rise) scr.hfp = int(scr.dots - scr.de_fall);
                         scr.htot = int(scr.dots - scr.hs_rise); scr.hs_rise = scr.dots; }
    if (!hs && scr.hs) { scr.hsw = int(scr.dots - scr.hs_rise); scr.hs_fall = scr.dots; }
    if (vs && !scr.vs) {
        scr.vfp = scr.dots - scr.de_fall; scr.vtot = scr.dots - scr.vs_rise; scr.vs_rise = scr.dots;
        scr.frame.swap(scr.px); scr.px.clear(); scr.frames++;
        scr.ragged = scr.bad; scr.bad = false;
    }
    if (!vs && scr.vs) { scr.vsw = scr.dots - scr.vs_rise; scr.last_de = scr.h; scr.h = 0; }
    scr.hs = hs; scr.vs = vs; scr.de = de;
}

// ------------------------------------------------------------------ clocks
static u64 now, t_sys, t_50, t_vid;     // ps, next edge of each clock
static bool c_sys, c_50, c_vid;
static int divider = 40, pending = 40, retargets;
static u64 half_vid() { return u64(500000.0 * divider / 1209.6 + 0.5); }

static void step() {
    now = std::min(t_sys, std::min(t_50, t_vid));
    bool e_sys = now == t_sys, e_50 = now == t_50, e_vid = now == t_vid;
    bool r_sys = e_sys && !c_sys, r_50 = e_50 && !c_50, r_vid = e_vid && !c_vid;
    // what the edge samples is settled already
    if (r_sys) { clocks++; ddr_edge(); cpu_edge(); }
    if (r_vid) video_edge();
    if (r_50 && t->mgmt_write && !t->mgmt_wait) {
        u32 d = t->mgmt_data;
        if (t->mgmt_address == 5) {
            pending = (d >> 8 & 255) + (d & 255);
            if ((d >> 17 & 1) != (pending & 1) || (d >> 16 & 1) || d >> 18 ||
                (d >> 8 & 255) - (d & 255) != u32(pending & 1)) fail("PLL counter word %x", d);
        } else if (t->mgmt_address == 2) { divider = pending; retargets++; }
        else if (t->mgmt_address != 0) fail("PLL register %d", t->mgmt_address);
    }
    if (e_sys) { c_sys = !c_sys; t->clk = c_sys; t_sys += 6667; }
    if (e_50)  { c_50 = !c_50; t->clk_50 = c_50; t_50 += 10000; }
    if (e_vid) { c_vid = !c_vid; t->clk_video = c_vid; t_vid += half_vid(); }
    t->eval();
    if (r_sys) { ddr_drive(); cpu_drive(); }
    if (r_50) t->mgmt_wait = rnd(3) == 0;
    if (r_sys || r_50) t->eval();
}
static void ticks(u64 n) { u64 end = clocks + n; while (clocks < end) step(); }
static void frames(int n) {
    int end = scr.frames + n; u64 limit = now + 200000000000ull;
    while (scr.frames < end) { step(); if (now > limit) fail("no frames"); }
}

// --------------------------------------------------------------------- bus
static u32 bus(u32 a, bool we, u32 data, u32 be) {
    t->bus_valid = 1; t->bus_addr = a; t->bus_we = we; t->bus_wdata = data; t->bus_be = be;
    t->eval();
    if (!t->selected) fail("%08x not selected", a);
    for (int i = 0; i < 2000; i++) {
        u64 c = clocks;
        while (clocks == c) {
            bool ready = t->ready; u32 q = t->rdata;
            step();
            if (clocks != c && ready) {
                if (t->error) fail("bus error");
                t->bus_valid = 0;
                if (rnd(2)) ticks(rnd(4));      // or straight on to the next
                return q;
            }
        }
    }
    fail("no ready at %08x", a);
}
constexpr u32 REG = 0x50f2a000, DAC = 0x50f24000;
static void wr(u32 a, u8 d) { bus(a, true, d << 24 | rnd(1 << 24), 8); }
static u8 rd(u32 a) { u32 q = bus(a, false, 0, 8); if (q << 8) fail("low bytes of %x", a); return q >> 24; }
static void wr16(u32 a, u16 d) {
    if (rnd(2)) bus(a, true, d << 16 | rnd(65536), 12);
    else { bus(a, true, (d >> 8) << 24 | rnd(1 << 24), 8);
           bus(a, true, (d & 255) << 16 | rnd(256) << 24, 4); }
}

// --------------------------------------------------------------------- I2C
static int line_sda = 1;
static void i2c_line(int scl, int sda) {
    line_sda = sda; t->scl = scl; t->sda = sda && t->sda_release; t->eval();
    for (int i = 0; i < 40; i++) { ticks(1); t->sda = line_sda && t->sda_release; }
}
static void i2c_start() { i2c_line(1, 1); i2c_line(1, 0); i2c_line(0, 0); }
static void i2c_stop() { i2c_line(0, 0); i2c_line(1, 0); i2c_line(1, 1); }
static bool i2c_byte(u8 d) {
    for (int i = 7; i >= 0; i--) { i2c_line(0, d >> i & 1); i2c_line(1, d >> i & 1); i2c_line(0, d >> i & 1); }
    i2c_line(0, 1); i2c_line(1, 1); bool ack = !t->sda; i2c_line(0, 1);
    return ack;
}
static void i2c_write(u8 sub, u8 d) {
    i2c_start(); CHECK(i2c_byte(0x50), 1, "address ack"); CHECK(i2c_byte(sub), 1, "register ack");
    CHECK(i2c_byte(d), 1, "data ack"); i2c_stop();
}
static void clock_set(u8 m, u8 n, u8 p, bool burst) {
    if (burst) { i2c_start(); i2c_byte(0x50); i2c_byte(1); i2c_byte(m); i2c_byte(n);
                 CHECK(i2c_byte(p), 1, "burst ack"); i2c_stop(); }
    else { i2c_write(1, m); i2c_write(2, n); i2c_write(3, p); }
    ticks(1200);
}

static void start(int monitor) {
    t->reset = 1; t->locked = 1; t->scl = t->sda = 1; t->monitor = monitor;
    ticks(20); t->reset = 0; ticks(5);
}

// ------------------------------------------------------------------- tests
static void test_regs() {
    const u8 sense[4][4] = {{6, 6, 6, 6}, {2, 2, 2, 2}, {7, 7, 7, 5}, {7, 3, 7, 6}};
    // drive 0, 1, 2, 4: VGA answers 7,7,7,5 and 16" 7,3,7,6 (57 and 6D)
    for (int mon = 0; mon < 4; mon++) {
        start(mon);
        const u8 drive[4] = {0, 1, 2, 4};
        u8 code = mon == 2 ? 0x57 : 0x6d;
        for (int i = 0; i < 4; i++) {
            wr(REG + 0x1c, drive[i]);
            u8 want = sense[mon][0];
            if (mon >= 2) want = drive[i] == 4 ? 4 | (code >> 4 & 3)
                               : drive[i] == 2 ? (code >> 3 & 1) << 2 | 2 | (code >> 2 & 1)
                               : drive[i] == 1 ? (code & 3) << 1 | 1 : 7;
            CHECK(rd(REG + 0x1c), want << 4, "sense monitor %d drive %d:", mon, drive[i]);
        }
    }
    start(0);
    CHECK(rd(REG), 0x80, "timing at reset"); CHECK(rd(REG + 4), 0, "mode"); CHECK(rd(REG + 0x18), 0, "enable");
    for (u32 a : {REG, REG ^ 0x00f00000u, REG ^ 0x00040000u}) { u8 v = rnd(5); wr(a + 4, 0xf8 | v); CHECK(rd(REG + 4), v, "mirror %x", a); }
    t->bus_valid = 1;
    for (u32 a : {0x50f2c000u, 0x50f28000u, 0x50f26000u, 0x50f0a000u, 0x51f2a000u, 0xf9000000u, 0x50f14000u}) {
        t->bus_addr = a; t->eval(); if (t->selected) fail("%x selected", a);
        ticks(5); if (t->ready) fail("ready for %x", a);
    }
    t->bus_valid = 0;
    wr(REG + 4, 3);
    bus(REG + 4, true, 0x01010101, 7); CHECK(rd(REG + 4), 3, "write without the top byte");
    bus(REG + 4, true, 0x02ffffff, 15); CHECK(rd(REG + 4), 2, "longword write");
    wr(REG + 0x104, 1); CHECK(rd(REG + 4), 2, "high offset"); CHECK(rd(REG + 0x104), 0, "high offset read");
    CHECK(rd(REG + 0x20), 0, "write-only"); CHECK(rd(REG + 0x60), 0, "write-only");
    // interrupt enable bits set and clear by bit 7
    wr(REG + 0x18, 0x83); CHECK(rd(REG + 0x18), 3, "set");
    wr(REG + 0x18, 0x01); CHECK(rd(REG + 0x18), 2, "clear");
    wr(REG + 0x18, 0xff); CHECK(rd(REG + 0x18), 3, "set more"); wr(REG + 0x18, 0x02);
    // the latch is set in the mode a machine reset leaves, whether or not enabled
    wr(REG, 6);
    wr(REG + 0x18, 0x01); wr(REG + 0x10, 0x55); CHECK(rd(REG + 0x10) & 0x7f, 0x54, "config");
    CHECK(t->irq, 0, "irq");
    ticks(75000000 / 60);
    CHECK(rd(REG + 0x10) & 1, 1, "latched while disabled"); CHECK(rd(REG + 0x14), 0, "masked status"); CHECK(t->irq, 0, "masked");
    wr(REG + 0x18, 0x81); ticks(3); CHECK(t->irq, 1, "irq"); CHECK(rd(REG + 0x14), 0x81, "status");
    wr(REG + 0x10, 0x54); ticks(3); CHECK(t->irq, 1, "writing 0 does not clear");
    wr(REG + 0x10, 0x55); ticks(3); CHECK(t->irq, 0, "cleared"); CHECK(rd(REG + 0x14), 0, "status cleared");
    // period
    u64 at[3];
    for (u64 &a : at) { while (!t->irq) step(); a = now; if (!t->vblank && a) ticks(30); CHECK(t->vblank, 1, "irq in blanking");
                        wr(REG + 0x10, 1); ticks(3); CHECK(t->irq, 0, "cleared"); }
    double period = (at[2] - at[1]) / 1e6, want = 864 * 525 / 30.24;
    if (std::fabs(period - want) > 1) fail("interrupt period %f us, want %f", period, want);
    // blanking bit: high through vblank, and high for 224 of 864 dots in a line
    int high = 0, looks = 0;
    for (u64 end = now + 2 * u64(want * 1e6); now < end; looks++) high += rd(REG + 0x10) >> 7;
    double part = double(high) / looks, blank = 1 - 640.0 * 480 / (864 * 525);
    if (std::fabs(part - blank) > 0.01) fail("blanking bit high %.3f of the time, want %.3f", part, blank);
    // chip reset stops the beam as the program sees it
    wr(REG + 0x18, 0x81); wr(REG + 0x10, 1); wr(REG + 8, 0); CHECK(rd(REG), 0x9f, "reset timing"); CHECK(rd(REG + 4), 0, "reset mode");
    CHECK(rd(REG + 0x18), 0, "reset enable"); wr(REG + 0x18, 0x81); wr(REG + 0x10, 1); ticks(75000000 / 30);
    CHECK(t->irq, 0, "irq while stopped");
    for (int i = 0; i < 500; i++) CHECK(rd(REG + 0x10) >> 7, 1, "blank while stopped");

    // RAMDAC against a model, random traffic
    u8 pal[256][3] = {}, latch[3] = {}, addr = 0; int idx = 0;
    start(0);
    for (int i = 0; i < 60000; i++) {
        u8 d = rnd(256);
        switch (rnd(i % 5000 < 2500 ? 4 : 40)) {
            case 0: if (rnd(4)) d = addr + rnd(5) - 2; wr(DAC, d); addr = d; idx = 0; memcpy(latch, pal[addr], 3); break;
            case 1: CHECK(rd(DAC), addr, "palette address"); break;
            case 2: wr(DAC + 8, d); if (++idx == 3) { idx = 0; addr++; } break;
            case 3: wr(DAC + 12, d); break;
            default:
                if (rnd(2)) { wr(DAC + 4, d); latch[idx] = d; if (++idx == 3) { idx = 0; memcpy(pal[addr++], latch, 3); } }
                else { CHECK(rd(DAC + 4), latch[idx], "palette %d.%d step %d", addr, idx, i);
                       if (idx == 1) addr++; if (++idx == 3) { idx = 0; memcpy(latch, pal[addr], 3); } }
        }
    }
    start(0); CHECK(rd(DAC + 4), 0, "palette cleared by reset");
}

static void test_i2c() {
    start(0);
    if (retargets) fail("the PLL moved before anyone asked");
    struct { u8 m, n, p; int div; } v[] = {
        {14, 27, 2, 40}, {0, 0, 0x62, 77}, {23, 42, 3, 21}, {14, 23, 2, 47}, {25, 32, 3, 30},
        {20, 32, 3, 24}, {1, 1, 1, 128}, {1, 255, 7, 21}, {25, 0, 3, 77}};
    int at = 40;
    for (int k = 0; k < 2; k++) for (auto &c : v) {
        clock_set(c.m, c.n, c.p, k);
        CHECK(divider, c.div, "divider for %d %d %d:", c.m, c.n, c.p); at = c.div;
    }
    clock_set(5, 9, 0x40, false); CHECK(divider, at, "out of range is ignored");
    for (int i = 0; i < 40; i++) {
        int m = 5 + rnd(40), n = 5 + rnd(60), p = 1 + rnd(3);
        clock_set(m, n, p, rnd(2));
        double want = 1209.6 / (3.9168 * (1 << p) * n / m);
        want = std::min(128.0, std::max(21.0, want));
        if (std::fabs(divider - want) > 0.6) fail("divider %d for %d %d %d, want %.2f", divider, m, n, p, want);
    }
    int keep = divider;
    i2c_start(); CHECK(i2c_byte(0x52), 0, "other write address"); CHECK(i2c_byte(3), 0, "ignored"); CHECK(i2c_byte(9), 0, "ignored"); i2c_stop();
    i2c_start(); CHECK(i2c_byte(0xde), 0, "DFAC's address"); i2c_stop();
    i2c_write(1, 14); i2c_write(2, 27); ticks(1200); CHECK(divider, keep, "only P starts it");
    // a repeated start, then a read of zeros ended by NAK
    i2c_start(); CHECK(i2c_byte(0x50), 1, "ack"); CHECK(i2c_byte(3), 1, "ack"); i2c_start(); CHECK(i2c_byte(0x51), 1, "read ack");
    int got = 0; for (int i = 0; i < 8; i++) { i2c_line(0, 1); i2c_line(1, 1); got = got << 1 | t->sda; i2c_line(0, 1); }
    CHECK(got, 0, "read data"); i2c_line(0, 1); i2c_line(1, 1); i2c_line(0, 1); CHECK(t->sda, 1, "released"); i2c_stop();
    i2c_write(3, 2); ticks(1200); CHECK(divider, 40, "after all that");
    // the picture follows
    wr(REG, 6); frames(3); CHECK(scr.htot, 864, "htotal");
}

static void drain() { cpu.on = false; while (cpu.active) step(); ticks(400); }

static void test_vram(int hard, bool resets) {
    start(0); mem.hard = hard;
    for (u32 i = 0; i < WORDS; i++) ddr[i] = rng();
    for (u32 a = 0; a < sizeof vram; a++) vram[a] = ddr_byte(a);
    wr(REG, 9); wr(REG + 4, 4); clock_set(23, 42, 3, true);    // the heaviest scan-out
    cpu.on = true;
    for (int round = 0; round < (resets ? 60 : 4); round++) {
        cpu.on = true; ticks(resets ? 3000 + rnd(3000) : 400000);
        if (resets) {
            // the CPU vanishes in the middle of whatever it was doing
            cpu.on = false; t->reset = 1; bool was = cpu.active; ticks(1);
            t->vram_req = 0; cpu.active = false; ticks(1 + rnd(40)); if (t->vram_ack) fail("acknowledge in reset");
            t->reset = 0; ticks(600);
            // a write cut short may or may not have been done
            if (was && cpu.we) for (int i = 0; i < (cpu.line ? 32 : 4); i++) vram[cpu.at + i] = ddr_byte(cpu.at + i);
            wr(REG, 9); wr(REG + 4, 4);
        }
    }
    drain(); memories_agree();
    printf("  %llu reads, %.1f clocks each; %llu writes, %.1f; worst %llu; %llu DDR3 beats read, %llu written, %llu holes; late lines %d\n",
        (unsigned long long)cpu.reads, double(cpu.total_read) / cpu.reads, (unsigned long long)cpu.writes,
        double(cpu.total_write) / cpu.writes, (unsigned long long)cpu.worst, (unsigned long long)mem.beats_read,
        (unsigned long long)mem.beats_written, (unsigned long long)mem.spikes, t->late_lines);
    CHECK(t->late_lines, 0, "late lines");
}

static void test_frame(int code, int depth, int window, const char *dir) {
    const Mode *m = nullptr;
    for (auto &x : modes) if (x.code == code) m = &x;
    if (!m) fail("no timing %d", code);
    start(rnd(4)); mem.hard = 1;
    for (u32 i = 0; i < WORDS; i++) ddr[i] = rng();
    for (u32 a = 0; a < sizeof vram; a++) vram[a] = ddr_byte(a);
    // a frame of the timing before, so that the change happens under way
    wr(REG, code == 6 ? 11 : 6); wr(REG + 4, 3); frames(1);
    if (scr.frame.empty()) frames(1);
    for (u32 p : scr.frame) if (p) fail("not black with an empty palette");
    u8 pal[256][3], clut[256][3];
    wr(DAC, 0); for (auto &e : pal) for (u8 &c : e) wr(DAC + 4, c = rnd(256));
    wr(DAC, 0); for (auto &e : clut) for (u8 &c : e) wr(DAC + 8, c = rnd(256));
    int key = rnd(256), wx = 0, wy = 0, ww = 0, wh = 0, fx = 0, fy = 0, ctl = 0;
    if (window) {
        ctl = 0x20 | (window & 1 ? 0 : 2) | (window & 2 ? 0x40 : 0);
        wx = window == 1 ? 0 : rnd(m->w - 40); wy = window == 1 ? 0 : rnd(m->h - 40);
        ww = window == 4 ? 900 : 1 + rnd(700); wh = window == 4 ? 700 : 1 + rnd(500);
        fx = window == 1 ? 0 : rnd(300); fy = window == 1 ? 0 : rnd(200);
        wr(DAC + 12, key); wr(REG + 0x20, ctl | 0x9d);
        wr16(REG + 0x60, wx); wr16(REG + 0x64, wy); wr16(REG + 0x70, ww); wr16(REG + 0x74, wh);
        wr16(REG + 0x80, fx); wr16(REG + 0x84, fy);
        // most of the picture is the key, so that the window shows
        cpu.on = false;
        u32 end = 0x1000 + m->stride * 8 * m->h;
        for (u32 a = 0x1000; a < end; a += 4) {
            u32 d = 0; for (int k = 0; k < 4; k++) d = d << 8 | u32(rnd(8) ? key : rnd(256));
            while (cpu.active) step();
            cpu_start(a, true, false, 15, 0, &d);
        }
    }
    wr(REG, 0x80 | code); wr(REG + 4, depth); wr(REG, code);
    static const u8 mnp[14][3] = {{}, {}, {0, 0, 0x62}, {}, {}, {}, {14, 27, 2}, {}, {}, {23, 42, 3}, {}, {14, 23, 2}, {25, 32, 3}, {20, 32, 3}};
    clock_set(mnp[code][0], mnp[code][1], mnp[code][2], rnd(2)); CHECK(divider, m->div, "divider");
    cpu.on = cpu.same = true;           // traffic that leaves the picture alone
    frames(4);

    CHECK(scr.frame.size(), m->w * m->h, "pixels"); CHECK(scr.w, m->w, "width"); CHECK(scr.last_de, m->h, "height"); CHECK(scr.ragged, false, "ragged");
    CHECK(scr.htot, m->htot, "htotal"); CHECK(scr.vtot, u64(m->htot) * m->vtot, "frame"); CHECK(scr.hsw, m->hs, "hsync"); CHECK(scr.hfp, m->hfp, "h porch");
    CHECK(scr.hbp, m->htot - m->w - m->hs - m->hfp, "h back porch");
    CHECK(scr.vsw, u64(m->vs) * m->htot, "vsync"); CHECK(scr.vfp, u64(m->vfp) * m->htot + m->htot - m->w, "v porch");
    int bad = 0, shown = 0;
    for (int y = 0; y < m->h; y++) for (int x = 0; x < m->w; x++) {
        u32 row = 0x1000 + y * (m->stride << depth), want;
        if (depth < 4) {
            int bits = 1 << depth, at = x * bits; u8 b = vram[row + (at >> 3)];
            int i = b >> (8 - bits - (at & 7)) & ((1 << bits) - 1);
            want = pal[i][0] << 16 | pal[i][1] << 8 | pal[i][2];
        } else {
            int p = vram[row + 2 * x] << 8 | vram[row + 2 * x + 1];
            want = pal[p >> 10 & 31][0] << 16 | pal[p >> 5 & 31][1] << 8 | pal[p & 31][2];
        }
        if (window && depth == 3 && x >= wx && x < wx + ww && y >= wy && y < wy + wh) {
            int sh = ctl >> 1 & 1, vx = fx + ((x - wx) >> sh), vy = fy + ((y - wy) >> sh);
            if (vx < 320 && vy < 240 && vram[row + x] == key) {
                u32 a = (ctl & 0x40 ? 0xc0000 : 0x97800) + vy * 640 + vx * 2; int p = vram[a] << 8 | vram[a + 1];
                want = clut[p >> 10 & 31][0] << 16 | clut[p >> 5 & 31][1] << 8 | clut[p & 31][2]; shown++;
            }
        }
        if (scr.frame[y * m->w + x] != want && bad++ < 5)
            printf("  (%d,%d) is %06x, want %06x\n", x, y, scr.frame[y * m->w + x], want);
    }
    if (dir) {
        std::string f = std::string(dir) + "/t" + std::to_string(code) + "d" + std::to_string(depth) + "w" + std::to_string(window) + ".ppm";
        FILE *o = fopen(f.c_str(), "wb"); fprintf(o, "P6 %d %d 255\n", m->w, m->h);
        for (u32 p : scr.frame) { fputc(p >> 16, o); fputc(p >> 8, o); fputc(p, o); }
        fclose(o);
    }
    if (bad) fail("%d wrong pixels", bad);
    if (window && depth == 3 && !shown) fail("the window never showed");
    CHECK(t->late_lines, 0, "late lines");
    drain(); memories_agree();
    printf("  %dx%d, %d bpp, %d window pixels, %llu DDR3 holes\n", m->w, m->h, 1 << depth, shown, (unsigned long long)mem.spikes);
    // blanking: black, and nothing fetched
    wr(REG, 0x80 | code); frames(2); u64 beats = mem.beats_read; frames(1);
    for (u32 p : scr.frame) if (p) fail("not black when blanked");
    CHECK(mem.beats_read, beats, "fetches while blanked"); CHECK(scr.vtot, u64(m->htot) * m->vtot, "frame while blanked");
}

int main(int argc, char **argv) {
    std::string what = argc > 1 ? argv[1] : "";
    auto arg = [&](int i) { return argc > i ? atoi(argv[i]) : 0; };
    int seed = arg(what == "frame" ? 5 : 2);
    rng.seed(seed); Verilated::randSeed(seed + 1); Verilated::randReset(2);
    t = new Vvideo_tb;
    t->clk = t->clk_50 = t->clk_video = 0; t->reset = 1; t->vram_req = 0; t->bus_valid = 0; t->eval();
    t_sys = 6667; t_50 = 3000 + rnd(9000); t_vid = 1000 + rnd(9000);
    if (what == "regs") test_regs();
    else if (what == "i2c") test_i2c();
    else if (what == "vram") test_vram(seed & 1, false);
    else if (what == "reset") test_vram(1, true);
    else if (what == "frame") test_frame(arg(2), arg(3), arg(4), argc > 6 ? argv[6] : nullptr);
    else fail("no such test");
    printf("PASS");
    for (int i = 1; i < argc && i < 6; i++) printf(" %s", argv[i]);
    printf("\n");
}
