// Self-checking bench for rtl/storage/ata.sv: a PIO driver on the board bus
// on one side and an hps_io model with random latency on the other.
#include "Vata.h"
#include "sdhost.h"
#include <cstring>
#include <memory>
#include <verilated.h>

static const uint32_t CS0 = 0x50f1a000, CS1 = 0x50f1a020, TIM = 0x50f1a040,
                      INTR = 0x50f1a100;
enum { DATA, ERR, CNT, SEC, CYL, CYH, DH, CMD };

struct Bench {
    VerilatedContext ctx;
    Vata d{&ctx};
    SdHost sd;
    Rng rng;
    std::vector<uint8_t> model;             // what the disk must contain
    uint64_t cyc = 0;
    int checks = 0;
    int spt = 63, heads = 16;

    explicit Bench(uint64_t seed) : sd(1, seed * 7 + 1), rng(seed) {
        d.clk = 0; d.reset = 1; d.fast = 1; d.bus_valid = 0; d.bus_we = 0;
        d.bus_addr = 0; d.bus_wdata = 0; d.bus_be = 0; d.vbl_irq = 0;
        d.img_mounted = 0; d.img_readonly = 0; d.img_size = 0;
        d.sd_ack = 0; d.sd_buff_addr = 0; d.sd_buff_dout = 0; d.sd_buff_wr = 0;
        clk(10);
        d.reset = 0;
        clk(2);
    }
    [[noreturn]] void fail(const char *what, uint64_t got = 0, uint64_t want = 0) {
        fprintf(stderr, "FAIL @%llu: %s (got %llx, want %llx)\n",
                (unsigned long long)cyc, what, (unsigned long long)got,
                (unsigned long long)want);
        exit(1);
    }
    void eq(uint64_t got, uint64_t want, const char *what) {
        checks++;
        if (got != want) fail(what, got, want);
    }
    void clk(int n = 1) {
        while (n-- > 0) {
            d.eval();
            sd.tick([&](int) {
                return SdHost::Req{bool(d.sd_rd), bool(d.sd_wr), d.sd_lba,
                                   d.sd_blk_cnt + 1u, uint16_t(d.sd_buff_din)};
            });
            d.clk = 1; d.eval();
            d.sd_ack = sd.out.ack & 1; d.sd_buff_addr = sd.out.addr;
            d.sd_buff_dout = sd.out.dout; d.sd_buff_wr = sd.out.wr;
            d.eval();
            d.clk = 0; d.eval();
            cyc++;
        }
    }
    uint32_t bus(bool we, uint32_t a, uint32_t w, int be) {
        if (rng(4) == 0) clk(rng(6));
        d.bus_valid = 1; d.bus_we = we; d.bus_addr = a; d.bus_wdata = w;
        d.bus_be = be;
        d.eval();
        if (!d.selected) fail("not selected", a);
        int n = 0;
        while (!d.ready) { clk(); if (++n > 2000) fail("bus hang", a); }
        uint32_t r = d.rdata;
        eq(d.error, 0, "bus error");
        clk();
        d.bus_valid = 0;
        d.bus_addr = rng.g();
        return r;
    }
    // Byte registers sit on bits 31:24
    int rd(int r) { return bus(0, CS0 + r * 4, 0, 8) >> 24; }
    int rdw(int r) { return bus(0, CS0 + r * 4, 0, 12) >> 16; }
    void wr(int r, int v) { bus(1, CS0 + r * 4, uint32_t(v) << 24, 8); }
    int alt() { return bus(0, CS1 + 6 * 4, 0, 8) >> 24; }
    void ctl(int v) { bus(1, CS1 + 6 * 4, uint32_t(v) << 24, 8); }

    void mount(uint64_t bytes, bool ro = false) {
        d.img_mounted = 1; d.img_size = bytes; d.img_readonly = ro;
        clk();
        d.img_mounted = 0; d.img_size = 0; d.img_readonly = 0;
        spt = 63; heads = 16;
    }
    int wait_idle(int us = 100000) {
        for (int64_t n = int64_t(us) * 75; n > 0;) {
            uint64_t c = cyc;
            int s = alt();
            if (!(s & 0x80)) return s;
            clk(rng(200));
            n -= int64_t(cyc - c);
        }
        fail("BSY stuck");
    }
    void wait_irq() {
        for (int n = 0; !d.ata_irq; n++) {
            clk();
            if (n > 8000000) fail("no interrupt");
        }
    }
    void expect_no_irq(int clks = 30) {
        for (int i = 0; i < clks; i++) {
            clk();
            if (d.ata_irq) fail("unexpected interrupt");
        }
    }
    // Ends a wait for a DRQ block or completion, by interrupt or polling
    int attention(bool irq) {
        if (irq) {
            wait_irq();
            eq(bus(0, INTR, 0, 4) >> 16 & 0xe0, 0xa0, "ATA bit in 50F1A101");
            return rd(CMD);
        }
        for (int n = 0; n < 400000; n++) {
            int s = rd(CMD);
            if (!(s & 0x80)) return s;
        }
        fail("poll timeout");
    }
    void address(uint32_t lba, int cnt, bool chs, int dev = 0) {
        wr(CNT, cnt);
        if (chs) {
            uint32_t t = lba / spt, c = t / heads;
            wr(SEC, lba % spt + 1);
            wr(CYL, c); wr(CYH, c >> 8);
            wr(DH, 0xa0 | dev << 4 | t % heads);
        } else {
            wr(SEC, lba); wr(CYL, lba >> 8); wr(CYH, lba >> 16);
            wr(DH, 0xe0 | dev << 4 | lba >> 24);
        }
    }
    // Where the task file must point after the command
    void check_address(uint32_t lba, bool chs) {
        uint32_t got;
        if (chs) got = ((rd(CYH) << 8 | rd(CYL)) * heads + (rd(DH) & 15)) * spt +
                       rd(SEC) - 1;
        else got = (rd(DH) & 15) << 24 | rd(CYH) << 16 | rd(CYL) << 8 | rd(SEC);
        eq(got, lba, "task file address");
    }
    void take(uint8_t *p, int bytes) {
        while (bytes > 0) {
            if (bytes >= 4 && rng(4)) {
                uint32_t v = bus(0, CS0, 0, 15);
                for (int i = 0; i < 4; i++) *p++ = v >> (24 - 8 * i);
                bytes -= 4;
            } else {
                uint32_t v = bus(0, CS0, 0, 12) >> 16;
                *p++ = v >> 8; *p++ = v;
                bytes -= 2;
            }
        }
    }
    void give(const uint8_t *p, int bytes) {
        while (bytes > 0) {
            if (bytes >= 4 && rng(4)) {
                bus(1, CS0, p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3], 15);
                p += 4; bytes -= 4;
            } else {
                bus(1, CS0, p[0] << 24 | p[1] << 16, 12);
                p += 2; bytes -= 2;
            }
        }
    }
    uint32_t sectors() const { return uint32_t(model.size() / 512); }

    // READ of any kind; stop_after < 0 runs to the end
    void read(int cmd, uint32_t lba, int cnt, int mult, bool chs, bool irq,
              int stop_after = -1) {
        int n = cnt ? cnt : 256;
        if (getenv("TRACE")) fprintf(stderr, "  read %x lba %u n %d\n", cmd, lba, n);
        address(lba, cnt, chs);
        wr(CMD, cmd);
        int step = cmd == 0xc4 ? mult : 1, done = 0;
        std::vector<uint8_t> b(512 * 8);
        while (done < n) {
            if (lba + done >= sectors()) {
                int s = attention(irq);
                eq(s & 0x89, 1, "status past the end");
                eq(rd(ERR), 0x10, "IDNF");
                eq(rd(CNT), (n - done) & 255, "count after error");
                check_address(lba + done, chs);
                expect_no_irq();
                return;
            }
            int k = std::min(step, n - done);
            if (lba + done + k > sectors()) k = sectors() - lba - done;
            int s = attention(irq);
            eq(s, 0x58, "DRQ status");
            if (rng(8) == 0) expect_no_irq();
            take(b.data(), k * 512);
            if (memcmp(b.data(), &model[size_t(lba + done) * 512], k * 512)) {
                for (int i = 0; i < k * 512; i++)
                    if (b[i] != model[size_t(lba + done) * 512 + i])
                        {
                        fprintf(stderr, "sector %u byte %d\n", lba + done, i);
                        fail("read data", b[i], model[size_t(lba + done) * 512 + i]);
                    }
            }
            checks++;
            done += k;
            if (stop_after >= 0 && done >= stop_after) return;
        }
        eq(alt(), 0x50, "status after read");
        eq(rd(CNT), 0, "count after read");
        check_address(lba + n - 1, chs);
        expect_no_irq();
    }
    void write(int cmd, uint32_t lba, int cnt, int mult, bool chs, bool irq,
               int stop_after = -1) {
        int n = cnt ? cnt : 256;
        if (getenv("TRACE")) fprintf(stderr, "  write %x lba %u n %d\n", cmd, lba, n);
        std::vector<uint8_t> b(size_t(n) * 512);
        for (auto &x : b) x = rng.g();
        address(lba, cnt, chs);
        wr(CMD, cmd);
        int step = cmd == 0xc5 ? mult : 1, done = 0;
        bool first = true;
        while (done < n && lba + done < sectors()) {
            int k = std::min(step, n - done);
            if (lba + done + k > sectors()) k = sectors() - lba - done;
            if (first) {
                int s = wait_idle();
                eq(s, 0x58, "first DRQ");
                eq(d.ata_irq, 0, "interrupt before the first block");
            } else eq(attention(irq), 0x58, "DRQ status");
            first = false;
            give(&b[size_t(done) * 512], k * 512);
            done += k;
            if (stop_after >= 0 && done >= stop_after) { pending = b; return; }
        }
        int s = attention(irq);
        for (int i = 0; i < done * 512; i++) model[size_t(lba) * 512 + i] = b[i];
        // good status means the platform has the data
        if (memcmp(&model[size_t(lba) * 512], &sd.image[0][size_t(lba) * 512],
                   size_t(done) * 512))
            fail("status before the data was handed over");
        checks++;
        if (done < n) {
            eq(s & 0x89, 1, "write past the end");
            eq(rd(ERR), 0x10, "IDNF");
            eq(rd(CNT), (n - done) & 255, "count after error");
            check_address(lba + done, chs);
        } else {
            eq(s, 0x50, "status after write");
            eq(rd(CNT), 0, "count after write");
            check_address(lba + n - 1, chs);
        }
        expect_no_irq();
    }
    std::vector<uint8_t> pending;

    int simple(int cmd, int feat = 0, int cnt = 0, int dh = 0xa0) {
        wr(ERR, feat); wr(CNT, cnt); wr(DH, dh); wr(CMD, cmd);
        wait_irq();
        int s = rd(CMD);
        expect_no_irq(4);
        return s;
    }
    std::vector<int> identify() {
        wr(DH, 0xa0);
        wr(CMD, 0xec);
        eq(attention(true), 0x58, "IDENTIFY status");
        std::vector<uint8_t> b(512);
        take(b.data(), 512);
        eq(alt(), 0x50, "status after IDENTIFY");
        std::vector<int> w(256);
        for (int i = 0; i < 256; i++) w[i] = b[2 * i] | b[2 * i + 1] << 8;
        return w;
    }
    void signature(bool diag) {
        eq(rd(ERR), 1, "diagnostic code");
        eq(rd(CNT), 1, "signature count"); eq(rd(SEC), 1, "signature sector");
        eq(rd(CYL), 0, "signature cyl"); eq(rd(CYH), 0, "signature cyl");
        eq(rd(DH) & 0x1f, 0, "signature head");
        (void)diag;
    }
    // The ROM's probe at 408848D0: an all-ones task file means no drive,
    // else soft reset, wait up to 10 s for DRDY and check the signature.
    bool rom_probe() {
        bus(1, TIM + 4, 0x04 << 16, 4);
        bus(1, TIM + 8, 0x01 << 16, 4);
        int e = rd(ERR), c = rd(CNT), s = rd(SEC), l = rd(CYL), h = rd(CYH),
            v = rd(DH);
        if ((e & c & s & l & h & v) == 0xff) return false;
        ctl(0x0e); clk(500); ctl(0x0a);
        for (int n = 0; (rd(CMD) & 0xd0) != 0x50; n++)
            if (n > 20000) fail("probe timeout");
        signature(false);
        ctl(0x08);
        return true;
    }
    void disk(uint32_t secs, bool ro = false) {
        model.resize(size_t(secs) * 512);
        for (size_t i = 0; i < model.size(); i += 8) {
            uint64_t v = rng.g();
            memcpy(&model[i], &v, 8);
        }
        sd.image[0] = model;
        mount(model.size(), ro);
        wait_idle();
    }
    void compare_image() {
        checks++;
        if (model != sd.image[0]) fail("image differs from the model");
    }
};

static void directed() {
    Bench b(1);
    // no disk
    for (int i = 0; i < 8; i++) b.eq(b.rdw(i), 0xffff, "absent drive");
    b.eq(b.rom_probe(), 0, "probe without a disk");
    b.wr(CMD, 0xec);
    b.expect_no_irq(2000);
    b.eq(b.bus(0, INTR, 0, 12), 0xff000000u | 0xff00, "interrupt register");
    b.d.vbl_irq = 1; b.clk(2);
    b.bus(1, INTR, 0x00020000, 4);
    b.eq(b.bus(0, INTR, 0, 15), 0xffc2ffc2u, "VBL and enables");
    b.d.vbl_irq = 0;
    b.bus(1, INTR, 0, 1);
    b.eq(b.bus(0, INTR, 0, 15), 0xff00ff00u, "enables cleared");
    b.eq(b.bus(0, TIM, 0, 15), 0xff20ff20u, "timing 0");
    b.eq(b.bus(0, TIM + 4, 0, 15), 0xff04ff04u, "timing 1");
    b.eq(b.bus(0, TIM + 8, 0, 15), 0xff01ff01u, "timing 2");
    b.bus(1, TIM + 4, 0xffffffff, 1);
    b.eq(b.bus(0, TIM + 4, 0, 15), 0xff3fff3fu, "active width");

    // plugging a drive in
    b.disk(5000);
    b.signature(false);
    b.eq(b.rom_probe(), 1, "probe with a disk");
    auto w = b.identify();
    b.eq(w[0] & 0x8040, 0x0040, "fixed ATA");
    b.eq(w[1], 5000 / 1008, "cylinders"); b.eq(w[3], 16, "heads");
    b.eq(w[6], 63, "sectors"); b.eq(w[27], 'M' << 8 | 'i', "model");
    b.eq(w[60] | w[61] << 16, 5000, "LBA capacity");
    b.eq(w[57] | w[58] << 16, 5000 / 1008 * 1008, "CHS capacity");
    b.eq(w[49] >> 9 & 1, 1, "LBA capable"); b.eq(w[59], 0, "multiple off");
    printf("  model '");
    for (int i = 10; i < 47; i++)
        if (i < 20 || i > 22) printf("%c%c", w[i] >> 8, w[i] & 255);
    printf("'\n");

    b.eq(b.simple(0xef, 0x03, 0x0b), 0x50, "PIO mode 3");
    b.eq(b.simple(0xef, 0x03, 0x22), 0x51, "DMA mode refused");
    b.eq(b.rd(ERR), 4, "ABRT");
    b.eq(b.simple(0xc4, 0, 1), 0x51, "READ MULTIPLE before SET MULTIPLE");
    b.eq(b.simple(0xc6, 0, 3), 0x51, "odd multiple");
    b.eq(b.simple(0xc6, 0, 16), 0x51, "multiple over the maximum");
    b.eq(b.simple(0xc6, 0, 8), 0x50, "SET MULTIPLE");
    b.eq(b.identify()[59], 0x108, "multiple setting");
    b.eq(b.simple(0x10), 0x50, "RECALIBRATE");
    for (int c : {0xe0, 0xe1, 0xe2, 0xe3, 0xe6, 0xe7, 0x94, 0x95, 0x96, 0x97, 0x99})
        b.eq(b.simple(c), 0x50, "power command");
    b.eq(b.simple(0xe5), 0x50, "CHECK POWER");
    b.eq(b.rd(CNT), 0xff, "active");
    b.eq(b.simple(0xc8), 0x51, "READ DMA refused");
    b.eq(b.simple(0x00), 0x51, "NOP");
    b.eq(b.simple(0x90), 0x50, "DIAGNOSTIC");
    b.signature(true);
    b.eq(b.simple(0x90, 0, 0, 0xb0), 0x50, "DIAGNOSTIC to device 1");

    // device 1 is absent, status reads zero
    b.wr(DH, 0xb0);
    b.eq(b.rd(CMD), 0, "device 1 status"); b.eq(b.alt(), 0, "device 1 status");
    b.wr(CMD, 0xec);
    b.expect_no_irq(2000);
    b.wr(DH, 0xa0);
    b.eq(b.rd(CMD), 0x50, "device 0 unaffected");

    // nIEN
    b.ctl(0x0a);
    b.wr(CMD, 0x10);
    b.expect_no_irq(2000);
    b.ctl(0x08);
    b.wait_irq();
    b.eq(b.alt(), 0x50, "alternate status"); b.eq(b.d.ata_irq, 1, "kept by it");
    b.rd(CMD);
    b.expect_no_irq();

    // seek and verify
    b.address(4999, 1, false); b.wr(CMD, 0x70);
    b.eq(b.attention(true), 0x50, "SEEK");
    b.address(5000, 1, false); b.wr(CMD, 0x70);
    b.eq(b.attention(true), 0x51, "SEEK past the end"); b.eq(b.rd(ERR), 0x10, "IDNF");
    b.address(4000, 0, false); b.wr(CMD, 0x40);
    b.eq(b.attention(true), 0x50, "VERIFY");
    b.address(4990, 11, false); b.wr(CMD, 0x40);
    b.eq(b.attention(true), 0x51, "VERIFY past the end");

    // CHS errors, then another translation
    b.wr(CNT, 1); b.wr(SEC, 0); b.wr(CYL, 0); b.wr(CYH, 0); b.wr(DH, 0xa0);
    b.wr(CMD, 0x20);
    b.eq(b.attention(true), 0x51, "sector 0"); b.eq(b.rd(ERR), 0x10, "IDNF");
    b.wr(SEC, 64); b.wr(CMD, 0x20);
    b.eq(b.attention(true), 0x51, "sector 64");
    b.eq(b.simple(0x91, 0, 17, 0xa4), 0x50, "INIT DEVICE PARAMETERS");
    b.spt = 17; b.heads = 5;
    w = b.identify();
    b.eq(w[54], 5000 / 85, "current cylinders"); b.eq(w[55], 5, "current heads");
    b.eq(w[56], 17, "current sectors");
    b.eq(w[57] | w[58] << 16, 5000 / 85 * 85, "current capacity");
    b.eq(w[1], 4, "default cylinders kept");
    for (int i = 0; i < 6; i++) b.read(0x20, b.rng(4900), b.rng.range(1, 90), 1, true, true);
    b.simple(0x91, 0, 63, 0xaf);
    b.spt = 63; b.heads = 16;

    // whole-range commands and the end of the disk
    b.read(0x20, 100, 0, 1, false, true);
    b.read(0xc4, 1000, 0, 8, false, false);
    b.write(0x30, 2000, 0, 1, false, true);
    b.write(0xc5, 2500, 0, 8, false, true);
    b.read(0xc4, 1990, 0, 8, true, true);
    b.read(0x20, 4995, 8, 1, false, true);
    b.read(0xc4, 4990, 20, 8, true, true);
    b.write(0x30, 4995, 8, 1, false, true);
    b.write(0xc5, 4989, 20, 8, false, false);
    b.write(0x30, 5000, 1, 1, false, true);
    b.compare_image();

    // read-only image
    b.disk(3000, true);
    b.address(5, 1, false); b.wr(CMD, 0x30);
    b.eq(b.attention(true), 0x51, "write to a read-only image");
    b.eq(b.rd(ERR), 4, "ABRT");
    b.read(0x20, 5, 3, 1, false, true);
    // unplugged
    b.mount(0);
    b.clk(4);
    b.eq(b.rdw(CMD), 0xffff, "unmounted");
    b.eq(b.rom_probe(), 0, "probe after unmount");

    // geometry of large drives, from the size alone
    struct { uint64_t secs; int cyl; } g[] = {
        {1008, 1}, {1023119, 1014}, {1023120, 1015}, {16514063, 16382},
        {16514064, 16383}, {17000000, 16383}, {0x0fffffff, 16383},
        {0x20000000, 16383}};
    for (auto &x : g) {
        b.mount(x.secs * 512);
        b.wait_idle();
        w = b.identify();
        uint64_t cap = std::min<uint64_t>(x.secs, 0x0fffffff);
        b.eq(w[1], x.cyl, "large geometry");
        b.eq(uint32_t(w[60] | w[61] << 16), cap, "large LBA capacity");
        b.eq(uint32_t(w[57] | w[58] << 16), uint64_t(x.cyl) * 1008, "large CHS capacity");
    }
    printf("directed: %d checks\n", b.checks);
}

static void soak(uint64_t seed, int ops) {
    Bench b(seed);
    b.sd.latency_max = seed % 3 == 0 ? 200 : 4000;
    b.disk(b.rng.range(1100, 6000));
    b.d.fast = seed % 4 != 0;
    if (!b.d.fast) { b.bus(1, TIM + 4, 0x04 << 16, 4); b.bus(1, TIM + 8, 0x01 << 16, 4); }
    int mult = 8;
    b.simple(0xc6, 0, mult);
    uint32_t pos = 0;
    for (int i = 0; i < ops; i++) {
        int n = b.rng(3) ? b.rng.range(1, 12) : b.rng.range(1, 60);
        // mostly runs, as a file system reads; short hops test ring hits
        switch (b.rng(5)) {
        case 0: pos = b.rng(b.sectors()); break;
        case 1: pos = pos > 6 ? pos - b.rng(6) : pos; break;
        case 2: pos += b.rng(20); break;
        default: break;
        }
        if (pos >= b.sectors()) pos = 0;
        uint32_t chs_max = b.sectors() / 1008 * 1008;
        bool chs = b.rng(3) == 0 && pos + n < chs_max, irq = b.rng(4) != 0;
        bool multi = b.rng(2);
        int stop = -1;
        int k = b.rng(40);
        if (k == 0) {
            mult = 1 << b.rng(4);
            b.simple(0xc6, 0, mult);
        } else if (k == 1) {
            // Main may announce the same image again
            for (size_t j = 0; j < 4096; j++) {
                size_t a = (size_t(pos) * 512 + j) % b.model.size();
                b.model[a] = b.sd.image[0][a] = b.rng.g();
            }
            int s = b.spt, h = b.heads;
            b.mount(b.model.size());
            b.spt = s; b.heads = h;
        } else if (k == 2) {
            b.eq(b.identify()[59], 0x100 | mult, "multiple setting");
        } else if (k == 3) b.clk(b.rng(20000));
        if (b.rng(12) == 0) stop = b.rng.range(1, n);
        if (getenv("TRACE"))
            fprintf(stderr, "@%llu op %d k %d pos %u n %d mult %d chs %d stop %d\n",
                    (unsigned long long)b.cyc, i, k, pos, n, mult, chs, stop);
        if (b.rng(3) == 0) {
            b.write(multi ? 0xc5 : 0x30, pos, n, mult, chs, irq, stop);
            if (stop >= 0 && !b.pending.empty()) {
                // abandon the command: by SRST, a machine reset, or another
                // command. Any prefix may have reached the image, nothing else.
                int how = b.rng(3);
                b.clk(b.rng(3000));
                if (how == 0) { b.ctl(0x0c); b.clk(b.rng(500)); b.ctl(0x08); }
                else if (how == 1) {
                    b.d.reset = 1; b.clk(b.rng.range(1, 400)); b.d.reset = 0;
                    if (!b.d.fast) {
                        b.bus(1, TIM + 4, 0x04 << 16, 4);
                        b.bus(1, TIM + 8, 0x01 << 16, 4);
                    }
                    mult = 0;
                } else { b.wait_idle(); b.wr(CMD, 0x10); }
                b.wait_idle();
                if (mult == 0) { mult = 8; b.simple(0xc6, 0, mult); }
                // A read waits for the write in flight. Keep it off that range:
                // what reached the image is only worked out below.
                uint32_t at;
                do at = b.rng(b.sectors() - 40);
                while (at + 9 > pos && at < pos + b.pending.size() / 512);
                b.read(0x20, at, 9, mult, false, true);
                bool ended = false;
                for (size_t s = 0; s < b.pending.size() / 512; s++) {
                    size_t a = (pos + s) * 512;
                    if (a >= b.model.size()) break;
                    bool fresh = !memcmp(&b.sd.image[0][a], &b.pending[s * 512], 512);
                    if (fresh && ended) b.fail("abandoned write has a hole");
                    if (!fresh) ended = true;
                    else memcpy(&b.model[a], &b.pending[s * 512], 512);
                }
                b.pending.clear();
            }
        } else {
            b.read(multi ? 0xc4 : 0x20, pos, n, mult, chs, irq, stop);
            if (stop >= 0 && b.rng(2)) { b.wait_idle(); b.wr(CMD, 0x10); b.wait_idle(); b.rd(CMD); }
            else if (stop >= 0) { b.ctl(0x0c); b.clk(b.rng(500)); b.ctl(0x08); b.wait_idle(); }
        }
        pos += n;
    }
    // let any read-ahead finish, then compare every byte
    b.clk(200000);
    b.compare_image();
    printf("soak %llu: %d checks, %llu ms, %llu/%llu reads/writes, %.1f/%.1f sectors each\n",
           (unsigned long long)seed, b.checks, (unsigned long long)(b.cyc / 75000),
           (unsigned long long)b.sd.reads, (unsigned long long)b.sd.writes,
           double(b.sd.blocks_rd) / b.sd.reads, double(b.sd.blocks_wr) / b.sd.writes);
}

// Register cycle times against MAME's formula, and throughput
static void timing() {
    Bench b(5);
    b.disk(4096);
    b.simple(0xc6, 0, 8);
    auto cost = [&](bool we, uint32_t a, int be, int idle) {
        b.clk(idle);
        b.d.bus_valid = 1; b.d.bus_we = we; b.d.bus_addr = a; b.d.bus_be = be;
        b.d.bus_wdata = 0;
        b.d.eval();
        int n = 0;
        while (!b.d.ready) { b.clk(); n++; }
        b.clk();
        b.d.bus_valid = 0;
        return n;
    };
    b.d.fast = 0;
    const double tick = 75.0 / 15.6672;
    auto near = [&](int got, double want, const char *what) {
        b.checks++;
        printf("  %s: %d clocks (MAME %.0f)\n", what, got, want);
        if (got < want - 4 || got > want + 10) b.fail(what, got, uint64_t(want));
    };
    near(cost(0, CS0 + 28, 8, 1000), 37.5 + 64 * tick, "status, reset timing");
    b.bus(1, TIM + 4, 0x04 << 16, 4);
    b.bus(1, TIM + 8, 0x01 << 16, 4);
    near(cost(0, CS0 + 28, 8, 1000), 37.5 + 4 * tick, "status, ROM timing");
    b.clk(1000);
    near(cost(1, CS0 + 28 - 4, 8, 1000), 29.5 + 4 * tick, "head write");
    near(cost(0, CS0, 15, 1000), 37.5 + (4 + 3 + 4) * tick, "32-bit data");
    for (int fast = 0; fast < 2; fast++) {
        b.d.fast = fast;
        b.sd.latency_min = b.sd.latency_max = 75 * 100;
        b.sd.gap_min = b.sd.gap_max = 5;
        b.address(0, 0, false);
        uint64_t t = b.cyc;
        b.wr(CMD, 0xc4);
        for (int s = 0; s < 256; s += 8) {
            b.wait_irq(); b.rd(CMD);
            for (int i = 0; i < 1024; i++) {
                uint32_t v = cost(0, CS0, 15, 0); (void)v;
            }
        }
        printf("  128 KB read, 100 us platform latency, fast=%d: %.2f MB/s\n",
               fast, 131072.0 / (double(b.cyc - t) / 75));
    }
    printf("timing: %d checks\n", b.checks);
}

int main(int argc, char **argv) {
    std::string m = argc > 1 ? argv[1] : "directed";
    if (m == "directed") directed();
    else if (m == "timing") timing();
    else soak(strtoull(m.c_str(), nullptr, 0), argc > 2 ? atoi(argv[2]) : 200);
    return 0;
}
