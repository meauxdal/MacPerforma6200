// Self-checking bench for rtl/storage/storage.sv: the 53C96 through the
// board bus and the turbo SCSI window, its three targets, and ATA beside
// it, against the hps_io model. Without a CD window handler the model is a
// stock Main; with one it answers the capability probe like our fork.
#include "Vstorage.h"
#include "sdhost.h"
#include <cstring>
#include <verilated.h>

static const uint32_t REG = 0x50f10000, DMA = 0x50f10100, ATA = 0x50f1a000;
enum { TCL, TCH, FIFO, CMD, STAT, INTR, STEP, FLAGS };
enum { DISK0 = 2, DISK1 = 3, CD = 1, IDE = 0 };
enum { DOUT, DIN, CMDP, STATUS };

struct Bench {
    VerilatedContext ctx;
    Vstorage d{&ctx};
    SdHost sd;
    Rng rng;
    uint64_t cyc = 0;
    int checks = 0, berrs = 0;
    std::vector<std::vector<uint8_t>> model{4};
    bool last_err = false;
    int last_clks = 0;

    explicit Bench(uint64_t seed) : sd(4, seed * 3 + 1), rng(seed) {
        memset(&d.clk, 0, 1);
        d.reset = 1; d.ata_fast = 1; d.bus_valid = 0; d.vbl_irq = 0;
        d.img_mounted = 0; d.sd_ack = 0; d.sd_buff_wr = 0;
        clk(100);
        d.reset = 0;
    }
    [[noreturn]] void fail(const char *w, uint64_t g = 0, uint64_t e = 0) {
        fprintf(stderr, "FAIL @%llu: %s (got %llx, want %llx)\n",
                (unsigned long long)cyc, w, (unsigned long long)g, (unsigned long long)e);
        exit(1);
    }
    void eq(uint64_t g, uint64_t e, const char *w) { checks++; if (g != e) fail(w, g, e); }
    void clk(int n = 1) {
        while (n-- > 0) {
            d.eval();
            sd.tick([&](int i) {
                return SdHost::Req{bool(d.sd_rd >> i & 1), bool(d.sd_wr >> i & 1),
                                   d.sd_lba[i], d.sd_blk_cnt[i] + 1u, uint16_t(d.sd_buff_din[i])};
            });
            d.clk = 1; d.eval();
            d.sd_ack = sd.out.ack; d.sd_buff_addr = sd.out.addr;
            d.sd_buff_dout = sd.out.dout; d.sd_buff_wr = sd.out.wr;
            d.eval(); d.clk = 0; d.eval();
            cyc++;
        }
    }
    uint32_t bus(bool we, uint32_t a, uint32_t w, int be) {
        a = (a & ~0x00fc0000u) | (a >> 12 == 0x50f1a ? 0x00f00000 : rng(64) << 18);
        if (rng(4) == 0) clk(rng(8));
        d.bus_valid = 1; d.bus_we = we; d.bus_addr = a; d.bus_wdata = w; d.bus_be = be;
        d.eval();
        if (!d.selected) fail("not selected", a);
        int n = 0;
        while (!d.ready) { clk(); if (++n > 120000000) fail("bus hang", a); }
        uint32_t r = d.rdata;
        last_err = d.error; last_clks = n;
        clk();
        d.bus_valid = 0;
        return r;
    }
    int rr(int r) {
        int v = bus(0, REG + r * 16, 0, 8) >> 24;
        eq(last_err, 0, "register read error");
        return v;
    }
    void wr(int r, int v) { bus(1, REG + r * 16, uint32_t(v) << 24, 8); eq(last_err, 0, "register write error"); }
    void tc(int n) { wr(TCL, n & 255); wr(TCH, n >> 8); }
    int irq(uint32_t us = 200000) {         // waits, returns the interrupt register
        for (uint64_t n = uint64_t(us) * 75; !d.scsi_irq; clk())
            if (!n--) fail("no SCSI interrupt");
        phase = rr(STAT) & 7;
        return rr(INTR);
    }
    int phase = 0;

    // Selection with the CDB in the FIFO, or the ROM's way through DMA
    bool select(int id, std::vector<uint8_t> cdb) {
        if (getenv("TRACE")) {
            fprintf(stderr, "@%llu id %d cdb", (unsigned long long)cyc, id);
            for (auto c : cdb) fprintf(stderr, " %02x", c);
            fprintf(stderr, "\n");
        }
        wr(STAT, id); wr(CMD, 1);
        if (rng(2)) {
            for (auto c : cdb) wr(FIFO, c);
            wr(CMD, 0x41);
        } else {
            tc(1); wr(CMD, 0xc1);
            if (d.scsi_irq || (clk(20), d.scsi_irq)) return !(irq() & 0x20);
            wr(CMD, 1); tc(1); wr(CMD, 0x90);
            for (size_t i = 0; i + 1 < cdb.size(); i++) wr(FIFO, cdb[i]);
            bus(1, DMA, uint32_t(cdb.back()) << 24, 8);
            eq(last_err, 0, "last CDB byte");
        }
        int i = irq();
        if (i & 0x20) return false;
        eq(i & 0x18, 0x18, "FC and BS after select");
        return true;
    }
    std::vector<uint8_t> data_in(int want) {
        std::vector<uint8_t> r;
        while (phase == DIN && int(r.size()) < want) {
            int n = std::min<int>(want - int(r.size()), rng(3) ? 512 : 4 * rng.range(1, 600));
            tc(n); wr(CMD, 0x90);
            int left = n;
            while (left > 1) {
                bool wide = left >= 4 && rng(5);
                uint32_t v = bus(0, DMA, 0, wide ? 15 : 12);
                if (last_err) fail("bus error in a data phase");
                for (int k = 0; k < (wide ? 4 : 2); k++) r.push_back(v >> (24 - 8 * k));
                left -= wide ? 4 : 2;
            }
            irq();
            if (left) r.push_back(rr(FIFO));    // the odd byte is left for the CPU
        }
        return r;
    }
    void data_out(const std::vector<uint8_t> &b, int stop = -1) {
        size_t p = 0;
        while (phase == DOUT && p < b.size()) {
            int n = std::min<int>(int(b.size() - p), rng(3) ? 512 : 4 * rng.range(1, 600));
            tc(n); wr(CMD, 0x90);
            while (n > 0) {
                auto at = [&](int k) { return uint32_t(p + k < b.size() ? b[p + k] : 0xee); };
                int w = n >= 4 && rng(5) ? 4 : 2;
                uint32_t v = at(0) << 24 | at(1) << 16 | (w == 4 ? at(2) << 8 | at(3) : 0);
                bus(1, DMA, v, w == 4 ? 15 : 12);
                if (last_err) fail("bus error in a data phase");
                w = std::min(w, n);             // an odd count ends on one byte
                p += w; n -= w;
                if (stop >= 0 && int(p) >= stop) return;
            }
            irq();
        }
    }
    int finish() {
        eq(phase, STATUS, "status phase");
        wr(CMD, 0x11);
        eq(irq() & 8, 8, "FC after ICCS");
        eq(rr(FLAGS) & 31, 2, "status and message");
        int s = rr(FIFO);
        eq(rr(FIFO), 0, "COMMAND COMPLETE");
        wr(CMD, 0x12);
        eq(irq() & 0x20, 0x20, "disconnect");
        return s;
    }
    struct Res { int st; std::vector<uint8_t> d; };
    Res in(int id, std::vector<uint8_t> cdb, int want) {
        if (!select(id, cdb)) return {-1, {}};
        Res r; r.d = data_in(want); r.st = finish(); return r;
    }
    int out(int id, std::vector<uint8_t> cdb, const std::vector<uint8_t> &b) {
        if (!select(id, cdb)) return -1;
        data_out(b);
        return finish();
    }
    int sense(int id) { auto r = in(id, {3, 0, 0, 0, 18, 0}, 18); return r.d[2] << 8 | r.d[12]; }
    static std::vector<uint8_t> rw10(int op, uint32_t l, int n) {
        return {uint8_t(op), 0, uint8_t(l >> 24), uint8_t(l >> 16), uint8_t(l >> 8), uint8_t(l), 0, uint8_t(n >> 8), uint8_t(n), 0};
    }
    void mount(int s, uint32_t secs, bool ro = false) {
        model[s].resize(size_t(secs) * 512);
        for (auto &x : model[s]) x = rng.g();
        sd.image[s] = model[s];
        pulse(s, model[s].size(), ro);
    }
    void pulse(int s, uint64_t bytes, bool ro = false) {
        d.img_mounted = 1 << s; d.img_size = bytes; d.img_readonly = ro;
        clk();
        d.img_mounted = 0; d.img_size = 0; d.img_readonly = 0;
        clk(200);
    }
    void read(int s, uint32_t l, int n) {
        int bs = s == CD ? 2048 : 512;
        auto r = in(s == CD ? 3 : s == DISK0 ? 0 : 1, rw10(0x28, l, n), n * bs);
        eq(r.st, 0, "READ status"); eq(r.d.size(), size_t(n) * bs, "READ length");
        if (memcmp(r.d.data(), &model[s][size_t(l) * bs], r.d.size())) fail("READ data");
    }
    void write(int s, uint32_t l, int n) {
        std::vector<uint8_t> b(size_t(n) * 512);
        for (auto &x : b) x = rng.g();
        eq(out(s == DISK0 ? 0 : 1, rw10(0x2a, l, n), b), 0, "WRITE status");
        memcpy(&model[s][size_t(l) * 512], b.data(), b.size());
        if (memcmp(&sd.image[s][size_t(l) * 512], b.data(), b.size())) fail("GOOD before the data was handed over");
    }
    void same() { for (int s = 0; s < 4; s++) { checks++; if (model[s] != sd.image[s]) fail("image differs", s); } }
    // ATA, just enough to run beside SCSI
    void ata_start(uint32_t l, int n) {
        bus(1, ATA + 8, uint32_t(n) << 24, 8); bus(1, ATA + 12, l << 24, 8);
        bus(1, ATA + 16, l >> 8 << 24, 8); bus(1, ATA + 20, 0, 8);
        bus(1, ATA + 24, 0xe0000000, 8); bus(1, ATA + 28, 0x20000000, 8);
    }
    void ata_finish(uint32_t l, int n) {
        for (int s = 0; s < n; s++) {
            for (int k = 0; !d.ata_irq; k++) { clk(); if (k > 9000000) fail("no ATA interrupt"); }
            eq(bus(0, ATA + 28, 0, 8) >> 24, 0x58, "ATA status");
            for (int i = 0; i < 128; i++) {
                uint32_t v = bus(0, ATA, 0, 15);
                const uint8_t *p = &model[IDE][(l + s) * 512 + i * 4];
                if (v != uint32_t(p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3])) fail("ATA data");
            }
            checks++;
        }
    }
};

static void cd_checks(Bench &b, uint32_t blocks) {
    auto r = b.in(3, {0x12, 0, 0, 0, 54, 0}, 54);
    b.eq(r.d.size(), 54, "INQUIRY length"); b.eq(r.d[0], 5, "CD type"); b.eq(r.d[1], 0x80, "removable");
    b.eq(memcmp(&r.d[8], "SONY    CD-ROM CDU-8004 1.9a", 28), 0, "CD identity");
    r = b.in(3, {0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0}, 8);
    b.eq(uint32_t(r.d[0] << 24 | r.d[1] << 16 | r.d[2] << 8 | r.d[3]), blocks - 1, "CD capacity");
    b.eq(r.d[6], 8, "CD block length");
    uint32_t m = blocks / 4500, s = blocks / 75 % 60, f = blocks % 75, t = blocks + 150;
    auto bcd = [](uint32_t v) { return v / 10 * 16 + v % 10; };
    r = b.in(3, {0x43, 0, 0, 0, 0, 0, 0, 0, 20, 0}, 20);
    std::vector<uint8_t> want = {0, 18, 1, 1, 0, 0x14, 1, 0, 0, 0, 2, 0, 0, 0x14, 0xaa, 0, 0, uint8_t(t / 4500), uint8_t(t / 75 % 60), uint8_t(t % 75)};
    b.eq(r.d == want, 1, "READ TOC");
    r = b.in(3, {0x43, 0, 0, 0, 0, 0, 0xaa, 0, 12, 0}, 12);
    b.eq(r.d[6], 0xaa, "lead-out track"); b.eq(r.d[11], t % 75, "lead-out frame"); b.eq(r.d[1], 10, "TOC length");
    r = b.in(3, {0x43, 0, 0, 0, 0, 0, 0, 0, 12, 0x40}, 12);
    b.eq(r.d[1], 10, "session info"); b.eq(r.d[10], 2, "session start");
    r = b.in(3, {0xc1, 0, 0, 0, 0, 0, 0, 0, 4, 0}, 4);
    b.eq(r.d[0] << 8 | r.d[1], 0x101, "Apple TOC range");
    r = b.in(3, {0xc1, 0, 0, 0, 0, 0, 0, 0, 4, 0x40}, 4);
    b.eq(r.d[0], bcd(m), "Apple lead-out M"); b.eq(r.d[1], bcd(s), "Apple lead-out S"); b.eq(r.d[2], bcd(f), "Apple lead-out F");
    r = b.in(3, {0xc1, 0, 0, 0, 0, 1, 0, 0, 8, 0x80}, 8);
    b.eq(r.d[0], 0x14, "Apple track control"); b.eq(r.d[4], 0x14, "repeated descriptor");
    r = b.in(3, {0x1a, 0, 0x30, 0, 36, 0}, 36);
    b.eq(memcmp(&r.d[14], "APPLE COMPUTER, INC   ", 22), 0, "Apple page");
    r = b.in(3, {0x1a, 0, 0x0e, 0, 28, 0}, 28);
    b.eq(r.d[12] << 8 | r.d[13], 0x0e0e, "audio page");
    r = b.in(3, {0xcc, 0, 0, 0, 0, 0, 0, 0, 6, 0}, 6);
    b.eq(r.d[0], 5, "audio idle");
    r = b.in(3, {0x42, 2, 0x40, 1, 0, 0, 0, 0, 16, 0}, 16);
    b.eq(r.d[1] << 8 | r.d[3], 0x150c, "sub-channel");
    r = b.in(3, {0xc2, 0, 0, 0, 0, 0, 0, 0, 9, 0}, 9);
    b.eq(r.d.size(), 9, "Q subcode");
    b.eq(b.in(3, {0xc9, 0, 0, 0, 0, 0, 0, 0, 0, 0}, 0).st, 2, "PLAY on a data disc");
    b.eq(b.sense(3), 0x564, "illegal mode for this track");
    std::vector<uint8_t> ok = {0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 8, 0}, bad = {0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 2, 0};
    b.eq(b.out(3, {0x15, 0x10, 0, 0, 12, 0}, ok), 0, "MODE SELECT 2048");
    b.eq(b.out(3, {0x15, 0x10, 0, 0, 12, 0}, bad), 2, "MODE SELECT 512");
    b.eq(b.sense(3), 0x526, "invalid parameter");
}

static void directed() {
    Bench b(21);
    b.clk(20000);
    b.eq(b.in(0, {0, 0, 0, 0, 0, 0}, 0).st, -1, "no disk at ID 0");
    b.eq(b.in(5, {0, 0, 0, 0, 0, 0}, 0).st, -1, "nothing at ID 5");
    b.eq(b.in(3, {0, 0, 0, 0, 0, 0}, 0).st, 2, "CD-ROM without a disc");
    b.eq(b.sense(3), 0x2b0, "no disc sense");

    // Turbo window without DRQ: a bus error after 40 us, both directions
    for (int we = 0; we < 2; we++)
        for (int be : {15, 12, 8}) {
            b.bus(we, DMA, 0, be);
            b.eq(b.last_err, 1, "stall ends in a bus error");
            if (b.last_clks < 3000 || b.last_clks > 3060) b.fail("stall time", b.last_clks, 3000);
        }
    printf("  stall without DRQ: bus error after %d clocks\n", b.last_clks);
    b.wr(8, 0x57);
    b.eq(b.rr(8), 0x57, "registers alive after bus errors");

    b.mount(DISK0, 400); b.mount(DISK1, 300, true); b.mount(CD, 4 * 4711); b.mount(IDE, 500);
    b.clk(100000);
    auto r = b.in(0, {0x12, 0, 0, 0, 36, 0}, 36);
    b.eq(memcmp(&r.d[8], "MiSTer  DISK", 12), 0, "disk identity");
    r = b.in(0, {0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0}, 8);
    b.eq(r.d[2] << 8 | r.d[3], 399, "disk capacity");
    r = b.in(0, {0x1a, 0, 0x30, 0, 36, 0}, 36);
    b.eq(memcmp(&r.d[14], "APPLE COMPUTER, INC", 19), 0, "Apple firmware page"); b.eq(r.d[2], 0, "writable");
    b.eq(b.in(1, {0x1a, 0, 0, 0, 4, 0}, 4).d[2], 0x80, "write protected");
    b.eq(b.in(1, b.rw10(0x2a, 1, 1), 0).st, 2, "write to a read-only disk");
    b.eq(b.sense(1), 0x727, "DATA PROTECT");
    b.eq(b.in(3, b.rw10(0x2a, 1, 1), 0).st, 2, "write to the CD-ROM");
    b.sense(3);
    cd_checks(b, 4711);
    if (b.sd.writes) b.fail("a stock Main was sent a CD command block");

    // A 32-bit access whose second halfword never gets DRQ
    b.select(0, b.rw10(0x28, 7, 1));
    b.tc(2); b.wr(CMD, 0x90);
    uint32_t v = b.bus(0, DMA, 0, 15);
    b.eq(b.last_err, 1, "second half times out");
    b.eq(v >> 16, b.model[DISK0][7 * 512] << 8 | b.model[DISK0][7 * 512 + 1], "first half");
    b.irq();
    b.tc(510); b.wr(CMD, 0x90);
    for (int i = 2; i < 512; i += 2) {
        v = b.bus(0, DMA, 0, 12) >> 16;
        b.eq(v, b.model[DISK0][7 * 512 + i] << 8 | b.model[DISK0][7 * 512 + i + 1], "halfwords after a bus error");
    }
    b.irq();
    b.eq(b.finish(), 0, "status after a split");
    // Odd counts: read leaves the last byte in the FIFO, write takes one
    r = b.in(3, {0x12, 0, 0, 0, 35, 0}, 35);
    b.eq(r.d.size(), 35, "odd read"); b.eq(r.d[34], '9', "odd byte");
    b.eq(b.out(0, {0x15, 0, 0, 0, 5, 0}, {1, 2, 3, 4, 5}), 0, "odd parameter list");

    // a slow platform holds the bus rather than failing the transfer
    b.sd.latency_min = b.sd.latency_max = 75 * 5000;
    b.select(0, b.rw10(0x28, 9, 1));
    b.tc(512); b.wr(CMD, 0x90);
    v = b.bus(0, DMA, 0, 15);
    b.eq(b.last_err, 0, "slow platform"); b.eq(b.last_clks > 75 * 4000, 1, "held for the platform");
    for (int i = 4; i < 512; i += 4) b.bus(0, DMA, 0, 15);
    b.irq(); b.eq(b.finish(), 0, "slow read");
    b.sd.latency_min = 50; b.sd.latency_max = 3000;

    // a machine reset with a write on its way: the sector must arrive whole
    for (int k = 0; k < 40; k++) {
        std::vector<uint8_t> p(1024);
        for (auto &x : p) x = b.rng.g();
        uint32_t l = b.rng(390);
        b.select(0, b.rw10(0x2a, l, 2));
        b.data_out(p, 520 + b.rng(400));
        b.clk(b.rng(6000));
        b.d.reset = 1; b.clk(b.rng.range(1, 300)); b.d.reset = 0;
        b.clk(b.rng(3000));
        b.wr(CMD, 2);
        uint32_t other = (l + 20) % 390;
        b.read(DISK0, other, 3);
        if (memcmp(&b.sd.image[DISK0][l * 512], p.data(), 512)) {
            // or not at all
            if (memcmp(&b.sd.image[DISK0][l * 512], &b.model[DISK0][l * 512], 512)) b.fail("torn sector");
        } else memcpy(&b.model[DISK0][l * 512], p.data(), 512);
    }
    b.same();
    // eject, then the disc returns after a SCSI bus reset
    b.eq(b.in(3, {0xc0, 0, 0, 0, 0, 0, 0, 0, 0, 0}, 0).st, 0, "eject");
    b.eq(b.in(3, {0, 0, 0, 0, 0, 0}, 0).st, 2, "ejected");
    b.wr(CMD, 3); b.eq(b.irq() & 0x80, 0x80, "bus reset interrupt");
    b.eq(b.in(3, {0, 0, 0, 0, 0, 0}, 0).st, 0, "disc back");
    b.read(CD, 16, 2);
    printf("directed: %d checks\n", b.checks);
}

// The Main fork: a probe answer, and the command block for an eject
static void windows() {
    Bench b(5);
    std::vector<uint32_t> cmds;
    b.sd.window = [&](int slot, bool wr, uint32_t lba, std::vector<uint8_t> &buf) {
        if (slot != CD || lba < 0x40000000) return false;
        if (wr) { cmds.push_back(lba); if ((lba >> 16 & 255) != buf[496] && lba < 0x7dfe0000) b.fail("CDB in the command block", buf[496], lba); return true; }
        if (lba == 0x7e120000) { static const uint8_t q[8] = {5, 0x80, 2, 2, 49, 0, 0, 0}; memcpy(buf.data(), q, 8); memcpy(&buf[8], "FROMMAIN", 8); }
        return true;
    };
    b.mount(CD, 4000);
    b.clk(200000);
    if (cmds.empty() || cmds[0] != 0x7dff0000) b.fail("reset notice", cmds.empty() ? 0 : cmds[0]);
    auto r = b.in(3, {0x12, 0, 0, 0, 54, 0}, 54);
    b.eq(memcmp(&r.d[8], "FROMMAIN", 8), 0, "INQUIRY built by Main");
    b.read(CD, 100, 5);
    cmds.clear();
    b.eq(b.in(3, {0xc0, 0, 0, 0, 0, 0, 0, 0, 0, 0}, 0).st, 0, "eject");
    b.eq(cmds.size() == 1 && cmds[0] == 0x7dc00000, 1, "eject forwarded before its status");
    printf("windows: %d checks\n", b.checks);
}

static void soak(uint64_t seed, int ops) {
    Bench b(seed);
    b.sd.latency_max = seed % 2 ? 4000 : 20000;
    b.mount(DISK0, 900); b.mount(DISK1, 700); b.mount(CD, 1600); b.mount(IDE, 800);
    b.clk(200000);
    for (int i = 0; i < ops; i++) {
        int n = b.rng.range(1, 24);
        bool ata = b.rng(3) == 0;           // an ATA read runs across it
        uint32_t al = b.rng(790);
        int an = b.rng.range(1, 9);
        if (ata) b.ata_start(al, an);
        switch (b.rng(5)) {
        case 0: b.read(DISK0, b.rng(870), n); break;
        case 1: b.read(DISK1, b.rng(670), n); break;
        case 2: b.read(CD, b.rng(390), b.rng.range(1, 8)); break;
        case 3: b.write(DISK0, b.rng(870), n); break;
        default: b.write(DISK1, b.rng(670), n); break;
        }
        if (ata) b.ata_finish(al, an);
    }
    b.same();
    printf("soak %llu: %d checks, %llu ms\n", (unsigned long long)seed, b.checks, (unsigned long long)(b.cyc / 75000));
}

int main(int argc, char **argv) {
    std::string m = argc > 1 ? argv[1] : "directed";
    if (m == "directed") directed();
    else if (m == "windows") windows();
    else soak(strtoull(m.c_str(), nullptr, 0), argc > 2 ? atoi(argv[2]) : 100);
}
