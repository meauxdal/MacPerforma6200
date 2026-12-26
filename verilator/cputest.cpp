// Bus errors (mem_err) into machine checks: a directed test of DSPPC603 on
// its own memory port. Built and run by cputest.sh. The upstream bench has
// no way to end a transaction in an error.
//
// RAM is 0-FFFF; everything else but the device word at F8000000 answers
// with mem_err and DEADBEEF. The handler at 200 logs SRR0, SRR1, its own
// MSR, r5 and r6, and returns to SRR0, or to r31 when that is not zero.
// BUSERR_TRACE=1 in the environment prints every retired operation.
#include "VDSPPC603.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>

static std::vector<uint32_t> ram(0x4000);
static uint32_t device = 0;
static uint32_t here;
static uint32_t emit(uint32_t w) { ram[here >> 2] = w; here += 4; return here - 4; }

static uint32_t D(int op, int rt, int ra, int imm) { return op << 26 | rt << 21 | ra << 16 | (imm & 0xFFFF); }
static uint32_t X(int rt, int ra, int rb, int xo) { return 31u << 26 | rt << 21 | ra << 16 | rb << 11 | xo << 1; }
static uint32_t spr(int n) { return (n & 31) << 5 | n >> 5; }
static uint32_t mtspr(int n, int r) { return X(r, 0, 0, 467) | spr(n) << 11; }
static uint32_t mfspr(int r, int n) { return X(r, 0, 0, 339) | spr(n) << 11; }
static void li32(int r, uint32_t v) { emit(D(15, r, 0, v >> 16)); emit(D(24, r, r, v)); }
static const uint32_t SYNC = X(0, 0, 0, 598), ISYNC = 0x4C00012C, RFI = 0x4C000064, BCTR = 0x4E800420;
static void set_msr(uint32_t v) { li32(3, v); emit(X(3, 0, 0, 146)); emit(ISYNC); }

struct Expect { uint32_t srr0, srr1, msr, r5, r6; const char* what; };
static std::vector<Expect> want;
static const uint32_t ME = 0x1000, TEA = 0x40000, LOG = 0x8000, BAD = 0xF0000000, DEV = 0xF8000000;

// load, then store, each followed by an add and by sync
static void data_tests(uint32_t srr1, const char* mode) {
    li32(4, BAD);
    li32(9, DEV);
    li32(6, 100);
    li32(5, 0);
    emit(D(32, 5, 4, 0x10));                                   // lwz r5: the add has not been done
    want.push_back({emit(D(14, 6, 6, 1)), srr1, 0, 0xDEADBEEF, 100, mode});
    li32(5, 1);
    emit(D(32, 5, 4, 0x20));
    want.push_back({emit(SYNC), srr1, 0, 0xDEADBEEF, 101, mode});
    li32(5, 2);
    emit(D(36, 5, 4, 0x30));                                   // stw
    want.push_back({emit(SYNC), srr1, 0, 2, 101, mode});
    emit(D(14, 6, 6, 1));
    emit(D(32, 5, 4, 0x40));                                   // two loads: one check each
    want.push_back({emit(D(32, 5, 4, 0x44)), srr1, 0, 0xDEADBEEF, 102, mode});
    want.push_back({emit(D(14, 6, 6, 1)), srr1, 0, 0xDEADBEEF, 102, mode});
    emit(D(36, 6, 9, 0));                                      // the device still answers
    emit(D(32, 5, 9, 0));
    emit(D(36, 5, 4, 0x50));
    want.push_back({emit(SYNC), srr1, 0, 103, 103, mode});
}

static void fetch_test(uint32_t target, uint32_t srr1, const char* mode) {
    uint32_t at = here;
    here += 8;                                                 // r31: where to go on
    li32(3, target);
    emit(mtspr(9, 3));
    emit(BCTR);
    uint32_t next = here;
    here = at;
    li32(31, next);
    here = next;
    want.push_back({target, srr1, 0, 103, 103, mode});
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    int stall = argc > 1 ? std::atoi(argv[1]) : 0;
    std::srand(argc > 2 ? std::atoi(argv[2]) : 1);

    here = 0x200;
    emit(mfspr(20, 26));
    emit(mfspr(21, 27));
    emit(X(22, 0, 0, 83));
    int regs[] = {20, 21, 22, 5, 6};
    for (int i = 0; i < 5; i++) emit(D(36, regs[i], 30, 4 * i));
    emit(D(14, 30, 30, 32));
    emit(D(11, 0, 31, 0));                                     // cmpwi r31, 0
    emit(0x41820000 | 12);                                     // beq +12
    emit(mtspr(26, 31));
    emit(D(14, 31, 0, 0));
    emit(RFI);

    here = 0x1000;
    li32(30, LOG);
    li32(31, 0);
    set_msr(ME);
    data_tests(ME | TEA, "caches off");
    fetch_test(BAD + 0x1000, ME | TEA, "fetch, caches off");
    li32(3, BAD | 2);                                          // DBAT0: 128 KB, uncached and guarded
    emit(mtspr(536, 3));
    li32(3, BAD | 0x2A);
    emit(mtspr(537, 3));
    li32(3, DEV | 2);
    emit(mtspr(538, 3));
    li32(3, DEV | 0x2A);
    emit(mtspr(539, 3));
    li32(3, 2);                                                // DBAT2: the RAM, cached
    emit(mtspr(540, 3));
    emit(mtspr(541, 3));
    li32(3, 0xCC00);                                           // HID0: ICE, DCE and their invalidates
    emit(SYNC);
    emit(mtspr(1008, 3));
    emit(ISYNC);
    set_msr(ME | 0x10);
    data_tests(ME | 0x10 | TEA, "caches and translation on");
    fetch_test(BAD + 0x2004, ME | 0x10 | TEA, "fetch, a line fill");
    // the fetch runs on into the bad addresses behind a taken branch: nothing
    li32(3, here + 28);
    emit(mtspr(8, 3));
    li32(3, 0xFFFC);
    emit(mtspr(9, 3));
    emit(BCTR);
    ram[0xFFFC >> 2] = 0x4E800020;                             // blr
    emit(D(14, 0, 0, 0));
    li32(8, 0x7FF0);
    emit(X(0, 8, 0, 86));                                      // dcbf: nothing there
    emit(D(36, 6, 8, 0));                                      // the end mark
    emit(SYNC);
    emit(X(0, 0, 8, 86));                                      // dcbf the mark and the log out
    li32(7, LOG);
    for (int i = 0; i < 16; i++) { emit(X(0, 0, 7, 86)); emit(D(14, 7, 7, 32)); }
    emit(SYNC);
    li32(8, DEV);
    li32(6, 0x600D);
    emit(D(36, 6, 8, 0));
    emit(0x48000000);                                          // b .

    VDSPPC603 dut;
    dut.reset_pc = 0x1000;
    dut.reset = 1;
    int wait = -1;
    long cycle = 0;
    for (; cycle < 200000 && device != 0x600D; cycle++) {
        dut.reset = cycle < 4;
        dut.mem_ack = 0;
        dut.mem_err = 0;
        if (dut.mem_req && !dut.reset) {
            if (wait < 0) wait = 1 + (std::rand() % 100 < stall ? std::rand() % 12 : 0);
            if (--wait == 0) {
                uint32_t a = dut.mem_addr << 2;
                bool ok = a < 0x10000 || (a == DEV && !dut.mem_line);
                dut.mem_ack = 1;
                dut.mem_err = !ok;
                for (int i = 0; i < (dut.mem_line ? 8 : 1); i++) {
                    uint32_t& w = a < 0x10000 ? ram[((a & (dut.mem_line ? ~31u : ~3u)) >> 2) + i] : device;
                    int slot = dut.mem_line ? 7 - i : 0;
                    if (ok && dut.mem_we) {
                        uint32_t m = 0;
                        for (int b = 0; b < 4; b++) if (dut.mem_line || (dut.mem_be >> b & 1)) m |= 0xFFu << 8 * b;
                        w = (w & ~m) | (dut.mem_wdata[slot] & m);
                    }
                    dut.mem_rdata[slot] = ok ? w : 0xDEADBEEF;
                }
                wait = -1;
            }
        }
        if (dut.trace_valid && std::getenv("BUSERR_TRACE")) std::printf("%ld %08X %08X r%d=%08X\n", cycle, dut.trace_pc, dut.trace_insn, dut.trace_reg_idx, dut.trace_reg_val & 0xFFFFFFFF);
        dut.clk = 1; dut.eval();
        dut.clk = 0; dut.eval();
    }
    int bad = device != 0x600D;
    if (bad) std::printf("the program did not end\n");
    for (size_t i = 0; i <= want.size(); i++) {
        const uint32_t* g = &ram[(LOG >> 2) + 8 * i];
        if (i == want.size()) {
            if (g[0]) { std::printf("one check too many, SRR0 %08X\n", g[0]); bad++; }
            break;
        }
        const Expect& e = want[i];
        if (g[0] == e.srr0 && g[1] == e.srr1 && g[2] == e.msr && g[3] == e.r5 && g[4] == e.r6) continue;
        std::printf("check %zu (%s): SRR0 %08X SRR1 %08X MSR %08X r5 %08X r6 %u, expected %08X %08X %08X %08X %u\n",
                    i, e.what, g[0], g[1], g[2], g[3], g[4], e.srr0, e.srr1, e.msr, e.r5, e.r6);
        bad++;
    }
    std::printf("bus errors, wait states %d%%: %s (%zu machine checks, %ld cycles)\n", stall, bad ? "FAIL" : "pass",
                want.size(), cycle);
    return bad != 0;
}
