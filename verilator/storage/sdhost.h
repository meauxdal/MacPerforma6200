// A model of MiSTer Main behind hps_io (WIDE=1, BLKSZ=2): one transaction
// at a time over all slots, with random latency and word spacing. Words
// carry the even disk byte in bits 7:0, as on hardware.
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <random>
#include <vector>

struct Rng {
    std::mt19937_64 g;
    explicit Rng(uint64_t s) : g(s) {}
    uint32_t operator()(uint32_t n) { return n ? uint32_t(g() % n) : 0; }
    uint32_t range(uint32_t a, uint32_t b) { return a + (*this)(b - a + 1); }
};

struct SdHost {
    struct Req { bool rd, wr; uint32_t lba; uint32_t blocks; uint16_t din; };
    struct Out { uint32_t ack = 0; uint16_t addr = 0, dout = 0; bool wr = false; };
    using Window = std::function<bool(int, bool, uint32_t, std::vector<uint8_t>&)>;

    std::vector<std::vector<uint8_t>> image;    // one per slot
    Window window;                              // non-image addresses
    Rng rng;
    int latency_min = 50, latency_max = 3000, gap_min = 4, gap_max = 9;
    uint64_t reads = 0, writes = 0, blocks_rd = 0, blocks_wr = 0;
    bool stopped = false;
    Out out;

    SdHost(int slots, uint64_t seed) : image(slots), rng(seed) {}
    bool idle() const { return st == IDLE; }

    // Call once per clock with the signals before the edge.
    template <class F> void tick(F req) {
        out.wr = false;
        if (addr_step && !--addr_step) out.addr++;
        switch (st) {
        case IDLE: {
            if (stopped) break;
            for (size_t i = 0; i < image.size(); i++) {
                Req r = req(int(i));
                if (r.rd || r.wr) {
                    if (r.rd && r.wr) fail("sd_rd and sd_wr together");
                    st = LATENCY;
                    wait = rng.range(latency_min, latency_max);
                    break;
                }
            }
            break;
        }
        case LATENCY:
            if (wait-- > 0) break;
            st = IDLE;
            // like Main, sample the request when it is about to be served
            for (size_t k = 0; k < image.size(); k++) {
                int i = int((k + turn) % image.size());
                Req r = req(i);
                if (!r.rd && !r.wr) continue;
                turn = i + 1;
                slot = i;
                cur = r;
                n = r.blocks * 256;
                buf.assign(n * 2, 0);
                if (r.rd) load();
                out.ack = 1u << i;
                out.addr = 0;
                pos = 0;
                wait = rng.range(20, 60);
                st = r.rd ? READ : WRITE;
                break;
            }
            break;
        case READ:
            if (wait-- > 0) break;
            if (pos == n) { finish(); break; }
            out.dout = uint16_t(buf[pos * 2] | buf[pos * 2 + 1] << 8);
            out.wr = true;
            addr_step = 2;
            pos++;
            wait = pos == n ? rng.range(5, 30) : rng.range(gap_min, gap_max);
            break;
        case WRITE:
            if (wait-- > 0) break;
            if (pos == n) { store(); finish(); break; }
            {
                uint16_t d = req(slot).din;
                buf[pos * 2] = uint8_t(d);
                buf[pos * 2 + 1] = uint8_t(d >> 8);
            }
            addr_step = 1;
            pos++;
            wait = pos == n ? rng.range(5, 30) : rng.range(gap_min, gap_max);
            break;
        }
    }
    [[noreturn]] static void fail(const char *m) {
        fprintf(stderr, "sdhost: %s\n", m);
        exit(1);
    }

private:
    enum { IDLE, LATENCY, READ, WRITE } st = IDLE;
    int wait = 0, slot = 0, turn = 0, addr_step = 0;
    uint32_t n = 0, pos = 0;
    Req cur{};
    std::vector<uint8_t> buf;

    void finish() { st = IDLE; out.ack = 0; }
    void load() {
        reads++;
        blocks_rd += cur.blocks;
        if (window && window(slot, false, cur.lba, buf)) return;
        auto &im = image[slot];
        uint64_t a = uint64_t(cur.lba) * 512;
        for (size_t i = 0; i < buf.size(); i++)
            buf[i] = a + i < im.size() ? im[a + i] : 0;
    }
    void store() {
        writes++;
        blocks_wr += cur.blocks;
        if (window && window(slot, true, cur.lba, buf)) return;
        auto &im = image[slot];
        uint64_t a = uint64_t(cur.lba) * 512;
        if (a + buf.size() > im.size()) fail("write past the image");
        for (size_t i = 0; i < buf.size(); i++) im[a + i] = buf[i];
    }
};
