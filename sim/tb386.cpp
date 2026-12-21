// The cpu386 core alone on SingleStepTests' 80386 suite (files from
// sim/moo.py convert): loads each test's registers and memory into the core at
// an instruction boundary, runs it to the HLT that ends the test and compares.
//
//   tb386 [-v] [-q] [-trace N] [-max N] FILE...
//     -v        print every failure (default: the first 5 of a file)
//     -trace N  print the microinstructions of test N (of the first file)
//     -lat N    memory answers after N clocks (default 0: in the same clock)
//
//   tb386 -rom FILE [-max N] [-trace-from N]
//     runs a 64 KB ROM image as QEMU's -bios would map it (at F0000 and at
//     FFFF0000, RAM elsewhere) from reset: port E9's bytes to stdout, a write
//     to port F4 ends the run (QEMU's isa-debug-exit), as does HLT with IF
//     clear
#include "Vcpu386.h"
#include "Vcpu386___024root.h"
#include "verilated.h"
#include "ucode_labels.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

static const char *REGN[20] = {"cr0", "cr3", "eax", "ebx", "ecx", "edx", "esi", "edi", "ebp",
                               "esp", "cs",  "ds",  "es",  "fs",  "gs",  "ss",  "eip", "eflags",
                               "dr6", "dr7"};
// Register file index of each test register (-1: not there)
static const int RFIDX[20] = {-1, -1, 0, 3, 1, 2, 6, 7, 5, 4, 9, 11, 8, 12, 13, 10, -1, -1, -1, -1};
enum { R_CS = 10, R_EIP = 16, R_EFLAGS = 17 };

struct Test {
    std::string name;
    uint32_t init[20];
    std::vector<std::pair<uint32_t, uint8_t>> iram, fram;
    uint32_t fmask, fin[20], flmask;
    uint8_t exc;
    uint32_t exc_flags;
};

static bool read_tests(const char *path, std::vector<Test> &out) {
    FILE *f = fopen(path, "rb");
    if (!f)
        return false;
    char magic[4];
    if (fread(magic, 1, 4, f) != 4 || memcmp(magic, "T386", 4)) {
        fclose(f);
        return false;
    }
    auto rd = [&](void *p, size_t n) { return fread(p, 1, n, f) == n; };
    for (;;) {
        Test t;
        uint16_t nl;
        if (!rd(&nl, 2))
            break;
        t.name.resize(nl);
        rd(&t.name[0], nl);
        rd(t.init, 80);
        uint32_t n;
        rd(&n, 4);
        for (uint32_t i = 0; i < n; i++) {
            uint32_t a;
            uint8_t v;
            rd(&a, 4);
            rd(&v, 1);
            t.iram.push_back({a, v});
        }
        rd(&t.fmask, 4);
        rd(t.fin, 80);
        rd(&t.flmask, 4);
        rd(&n, 4);
        for (uint32_t i = 0; i < n; i++) {
            uint32_t a;
            uint8_t v;
            rd(&a, 4);
            rd(&v, 1);
            t.fram.push_back({a, v});
        }
        rd(&t.exc, 1);
        rd(&t.exc_flags, 4);
        out.push_back(std::move(t));
    }
    fclose(f);
    return true;
}

static Vcpu386 *top;
static std::vector<uint8_t> rom;
static bool rom_mode, rom_exit;
static uint64_t trace_from = ~0ull;
// A test interrupt source (ROM mode): OUT EA,v asks for INTR with vector v
// about 100 clocks later (until it is acknowledged), OUT EB pulses NMI
static uint64_t intr_at = ~0ull, nmi_at = ~0ull;
static uint8_t intr_vec;
static std::unordered_map<uint32_t, uint8_t> mem;
static uint64_t cycles, insts;
static int latency, wait_cnt;
static bool tracing;

static const char *ulabel(int a) {
    const char *best = "?";
    int ba = -1;
    for (int i = 0; ulabels[i].name; i++)
        if (ulabels[i].addr <= a && ulabels[i].addr > ba) {
            ba = ulabels[i].addr;
            best = ulabels[i].name;
        }
    static char buf[64];
    snprintf(buf, sizeof buf, "%s+%d", best, a - ba);
    return buf;
}

static uint32_t eflags_of(Vcpu386___024root *r);
static void tick() {
    auto *r = top->rootp;
    // Memory answers the request of this clock: a dword, by byte enables
    top->m_ack = 0;
    top->m_ackg = 0;
    // (a withdrawn request: the one of this clock, if any, is a new one)
    if (top->m_abort)
        wait_cnt = 0;
    if (top->m_req) {
        // (no acknowledge in a request's first clock but an interrupt
        // acknowledge's: the CPU tells a prefetch's from pf_inflight)
        if (wait_cnt < (latency < 1 && !top->m_inta ? 1 : latency))
            wait_cnt++;
        else {
            top->m_ack = 1;
            top->m_ackg = (cycles & 7) != 3;      // (the guess, now and then wrong)
            wait_cnt = 0;
            uint32_t a = top->m_addr, d = 0;
            for (int i = 0; i < 4; i++) {
                uint8_t v;
                if (top->m_inta)
                    v = intr_vec;
                else if (top->m_io)
                    v = 0xff;
                else if (rom_mode && ((a + i >= 0xf0000 && a + i < 0x100000) || a + i >= 0xffff0000))
                    v = rom[(a + i) & 0xffff];
                else {
                    auto it = mem.find(a + i);
                    v = it == mem.end() ? 0 : it->second;
                }
                d |= (uint32_t)v << (8 * i);
            }
            top->m_rdata = d;
            if (top->m_inta) {
                top->intr = 0;
                intr_at = ~0ull;
            }
        }
    }
    top->eval();
    if (cycles == trace_from)
        tracing = true;
    if (tracing)
        printf("  %5llu upc %4d %-18s fp %08x t %08x mdr %08x addr %08x r %08x fl %05x%s\n",
               (unsigned long long)cycles, r->cpu386__DOT__upc, ulabel(r->cpu386__DOT__upc),
               r->cpu386__DOT__fp, r->cpu386__DOT__t, r->cpu386__DOT__mdr,
               r->cpu386__DOT__addr, r->cpu386__DOT__rq, eflags_of(r),
               top->m_req ? (top->m_ack ? (top->m_we ? " W" : " R") : " wait") : "");
    if (top->m_req && top->m_ack && top->m_we) {
        for (int i = 0; i < 4; i++) {
            if (!(top->m_be >> i & 1))
                continue;
            uint32_t a = top->m_addr + i;
            uint8_t v = top->m_wdata >> (8 * i);
            if (tracing)
                printf("        write %s %08x = %02x\n", top->m_io ? "io" : "mem", a, v);
            if (!top->m_io)
                mem[a] = v;
            else if (rom_mode && (a & 0xffff) == 0xe9) {
                putchar(v);
                fflush(stdout);
            } else if (rom_mode && (a & 0xffff) == 0xf4)
                rom_exit = true;
            else if (rom_mode && (a & 0xffff) == 0xea) {
                intr_vec = v;
                intr_at = cycles + 100;
            } else if (rom_mode && (a & 0xffff) == 0xeb)
                nmi_at = cycles + 100;
        }
    }
    int upc0 = r->cpu386__DOT__upc;
    top->clk = 1;
    top->eval();
    top->clk = 0;
    top->eval();
    cycles++;
    if (r->cpu386__DOT__upc == U_FETCH && r->cpu386__DOT__ve && upc0 != U_FETCH)
        insts++;
}

static uint32_t eflags_of(Vcpu386___024root *r) {
    uint32_t f = 2;
    f |= r->cpu386__DOT__cf << 0;
    f |= r->cpu386__DOT__pf << 2;
    f |= r->cpu386__DOT__af << 4;
    f |= r->cpu386__DOT__zf << 6;
    f |= r->cpu386__DOT__sf << 7;
    f |= r->cpu386__DOT__tf << 8;
    f |= r->cpu386__DOT__ifl << 9;
    f |= r->cpu386__DOT__df << 10;
    f |= r->cpu386__DOT__of << 11;
    f |= r->cpu386__DOT__iopl << 12;
    f |= r->cpu386__DOT__nt << 14;
    f |= r->cpu386__DOT__rf_fl << 16;
    f |= r->cpu386__DOT__vm << 17;
    return f;
}

static void set_eflags(Vcpu386___024root *r, uint32_t f) {
    r->cpu386__DOT__cf = f & 1;
    r->cpu386__DOT__pf = (f >> 2) & 1;
    r->cpu386__DOT__af = (f >> 4) & 1;
    r->cpu386__DOT__zf = (f >> 6) & 1;
    r->cpu386__DOT__sf = (f >> 7) & 1;
    r->cpu386__DOT__tf = (f >> 8) & 1;
    r->cpu386__DOT__ifl = (f >> 9) & 1;
    r->cpu386__DOT__df = (f >> 10) & 1;
    r->cpu386__DOT__of = (f >> 11) & 1;
    r->cpu386__DOT__iopl = (f >> 12) & 3;
    r->cpu386__DOT__nt = (f >> 14) & 1;
    r->cpu386__DOT__rf_fl = (f >> 16) & 1;
    r->cpu386__DOT__vm = (f >> 17) & 1;
}

// Run one test; returns true if it passed, else describes the differences
static bool run_test(const Test &t, std::string &why, uint64_t max_cycles) {
    auto *r = top->rootp;
    mem.clear();
    for (auto &p : t.iram)
        mem[p.first] = p.second;
    // Reset, then run the reset microcode to the first instruction
    top->rst = 1;
    tick();
    top->rst = 0;
    for (int i = 0; i < 1000 && r->cpu386__DOT__upc != U_FETCH; i++)
        tick();
    if (r->cpu386__DOT__upc != U_FETCH) {
        why = "reset does not reach fetch";
        return false;
    }
    // Real mode state
    for (int i = 0; i < 20; i++)
        if (RFIDX[i] >= 0)
            r->cpu386__DOT__rf[RFIDX[i]] = i >= R_CS ? (t.init[i] & 0xffff) : t.init[i];
    // (and the general registers' copy, the second read port)
    for (int g = 0; g < 8; g++) {
        uint32_t v = r->cpu386__DOT__rf[g];
        r->cpu386__DOT__gpr0[g] = v & 0xff;
        r->cpu386__DOT__gpr1[g] = (v >> 8) & 0xff;
        r->cpu386__DOT__gpr2[g] = (v >> 16) & 0xff;
        r->cpu386__DOT__gpr3[g] = v >> 24;
    }
    static const int segs[6] = {12, 10, 15, 11, 13, 14};    // es cs ss ds fs gs
    for (int s = 0; s < 6; s++) {
        r->cpu386__DOT__rf[16 + s] = (t.init[segs[s]] & 0xffff) << 4;
        r->cpu386__DOT__rf[24 + s] = 0xffff;
        r->cpu386__DOT__sbase[s] = (t.init[segs[s]] & 0xffff) << 4;
        r->cpu386__DOT__slim[s] = 0xffff;
    }
    r->cpu386__DOT__fp = ((t.init[R_CS] & 0xffff) << 4) + t.init[R_EIP];
    r->cpu386__DOT__flim = ((t.init[R_CS] & 0xffff) << 4) + 0xffff;
    // The prefetch queue starts again at the new FP
    r->cpu386__DOT__pf_pp = r->cpu386__DOT__fp & ~3u;
    r->cpu386__DOT__pf_kill = r->cpu386__DOT__pf_inflight;
    r->cpu386__DOT__pf_miss = 0;
    set_eflags(r, t.init[R_EFLAGS]);
    top->eval();

    uint64_t start = cycles;
    while (!top->halted && cycles - start < max_cycles)
        tick();
    if (!top->halted) {
        why = "no HLT (upc " + std::string(ulabel(r->cpu386__DOT__upc)) + ")";
        return false;
    }
    bool ok = true;
    char buf[256];
    for (int i = 0; i < 20; i++) {
        uint32_t got, want = t.fin[i], m = 0xffffffff;
        if (RFIDX[i] >= 0) {
            got = r->cpu386__DOT__rf[RFIDX[i]];
            if (i >= R_CS)
                m = 0xffff;
        } else if (i == R_EIP)
            got = r->cpu386__DOT__fp - r->cpu386__DOT__rf[17];
        else if (i == R_EFLAGS) {
            got = eflags_of(r);
            m = t.flmask;
        } else
            continue;
        if ((got & m) != (want & m)) {
            snprintf(buf, sizeof buf, " %s=%08x(want %08x)", REGN[i], got & m, want & m);
            why += buf;
            ok = false;
        }
    }
    for (auto &p : t.fram) {
        uint8_t got = mem.count(p.first) ? mem[p.first] : 0, want = p.second, m = 0xff;
        if (t.exc != 0xff && (p.first == t.exc_flags || p.first == t.exc_flags + 1))
            m = p.first == t.exc_flags ? (t.flmask & 0xff) : ((t.flmask >> 8) & 0xff);
        if ((got & m) != (want & m)) {
            snprintf(buf, sizeof buf, " [%06x]=%02x(want %02x)", p.first, got, want);
            why += buf;
            ok = false;
        }
    }
    return ok;
}

static int run_rom(const char *path, uint64_t max_cycles) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "cannot read %s\n", path);
        return 2;
    }
    rom.assign(65536, 0xff);
    size_t n = fread(rom.data(), 1, 65536, f);
    fclose(f);
    if (n != 65536)
        fprintf(stderr, "warning: %s is %zu bytes, not 64 KB\n", path, n);
    rom_mode = true;
    top->rst = 1;
    tick();
    tick();
    top->rst = 0;
    auto *r = top->rootp;
    while (!rom_exit && cycles < max_cycles) {
        if (cycles >= intr_at)
            top->intr = 1;
        top->nmi = cycles >= nmi_at && cycles < nmi_at + 4;
        tick();
        if (top->halted && !r->cpu386__DOT__ifl)
            break;
    }
    fprintf(stderr, "[%llu clocks, %llu instructions (%.2f clocks each), %s]\n",
            (unsigned long long)cycles, (unsigned long long)insts,
            insts ? (double)cycles / insts : 0.0,
            rom_exit ? "exit" : top->halted ? "halted" : "out of time");
    return rom_exit ? 0 : 1;
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    top = new Vcpu386;
    bool verbose = false, quiet = false;
    int trace_n = -1, limit_n = 1 << 30;
    const char *rom_path = nullptr;
    uint64_t max_cycles = 200000;
    std::vector<const char *> files;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-v"))
            verbose = true;
        else if (!strcmp(argv[i], "-q"))
            quiet = true;
        else if (!strcmp(argv[i], "-trace") && i + 1 < argc)
            trace_n = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-lat") && i + 1 < argc)
            latency = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-rom") && i + 1 < argc)
            rom_path = argv[++i];
        else if (!strcmp(argv[i], "-trace-from") && i + 1 < argc)
            trace_from = atoll(argv[++i]);
        else if (!strcmp(argv[i], "-n") && i + 1 < argc)
            limit_n = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-max") && i + 1 < argc)
            max_cycles = atoll(argv[++i]);
        else if (argv[i][0] != '+')
            files.push_back(argv[i]);
    }
    top->clk = 0;
    top->rst = 1;
    top->intr = 0;
    top->nmi = 0;
    top->eval();
    if (rom_path) {
        int rc = run_rom(rom_path, max_cycles == 200000 ? 100000000ull : max_cycles);
        delete top;
        return rc;
    }

    long total = 0, passed = 0, files_ok = 0;
    uint64_t test_cycles = 0;
    for (size_t fi = 0; fi < files.size(); fi++) {
        std::vector<Test> tests;
        if (!read_tests(files[fi], tests)) {
            printf("%s: cannot read\n", files[fi]);
            continue;
        }
        if ((int)tests.size() > limit_n)
            tests.resize(limit_n);
        int pass = 0, shown = 0;
        for (size_t i = 0; i < tests.size(); i++) {
            if (trace_n >= 0) {
                if ((int)i != trace_n)
                    continue;
                printf("trace %s\n", tests[i].name.c_str());
                tracing = true;
            }
            std::string why;
            uint64_t c0 = cycles;
            bool ok = run_test(tests[i], why, max_cycles);
            test_cycles += cycles - c0;
            tracing = false;
            if (ok)
                pass++;
            else if (verbose || shown < 5 || trace_n >= 0) {
                printf("  FAIL %s #%zu %s:%s\n", files[fi], i, tests[i].name.c_str(), why.c_str());
                shown++;
            }
        }
        total += tests.size();
        passed += pass;
        if (pass == (int)tests.size())
            files_ok++;
        if (!quiet || pass != (int)tests.size())
            printf("%s: %d/%zu\n", files[fi], pass, tests.size());
        fflush(stdout);
    }
    printf("total: %ld/%ld tests, %ld/%zu files, %.1f clocks a test\n", passed, total,
           files_ok, files.size(), total ? (double)test_cycles / total : 0.0);
    delete top;
    return passed == total ? 0 : 1;
}
