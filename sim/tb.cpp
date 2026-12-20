// Simulation of the whole system (rtl/pc_sys.sv) with models of what the
// board has around it: the SDRAM, the SPI flash with the ROMs, an SD card
// with a disk image, a USB keyboard's reports and a monitor that keeps the
// frames.
//
//   Vpc_sys --rom build/roms.bin [--sd disk.img] [--sdsc] [--ms N]
//           [--frames DIR] [--every N] [--keys "text" --keys-at MS]
//           [--trace] [--no-flash]
//
// --sd       the card's contents (written back to the file with --sd-save)
// --sdsc     the card is byte-addressed (a card of 2 GB or less)
// --sd-access N  bytes the card takes before a read's data (default 3)
// --frames   keep a frame every --every frames (default 30) and the last
//            one, as PPM, in DIR
// --keys     types the text on the USB keyboard from --keys-at ms on
//            (\n Enter, \e Esc, | half a second's pause)
// --fast-rom the ROMs straight into the SDRAM model (the loader skipped)
// --warm     the BIOS's memory test is skipped (the warm boot flag is set)
// --pty      the board's USB serial port as a pseudo-terminal (its name
//            printed, and a symbolic link to it at --pty-link PATH), at the
//            PC's link's rate (115200)
// --trace    prints every CPU bus cycle (from --trace-from MS on)
// --watch LO HI  prints the CPU's memory cycles at addresses LO-HI (hex)
// --ram-log  prints each new 4K page of RAM (below A0000) the CPU runs code in
// --ips N    the last N instructions' CS:EIP at the end
// --trap-ah HH  prints CS:EIP and the registers at each instruction (the
//            first 40) that begins with AH = HH and CX in --trap-cx to
//            --trap-cx-max (hex)
// --profile  clocks per instruction, by CS:EIP, at the end
// --utrace EIP N  from when the instruction at linear EIP (hex) first
//            begins, N clocks of microcode: address, label, advance, bus
// --regs     with --ips: also the registers as each began (EAX-EDI, the
//            selectors, CPL, PE, VM, IF, the last exception's vector)
// --dma-log  prints the Sound Blaster's DMA request and the 8237's lines as
//            they change while it asks
// Prints port 80h's POST codes and port E9h's bytes as they come, and at
// the end what the models counted (an error in the SDRAM's protocol or in
// the HDMI signal makes the run fail).
#include <cstdint>
#include <cstdio>
#include <deque>
#include <fcntl.h>
#include <termios.h>
#include <unistd.h>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <string>
#include <map>
#include "ucode_labels.h"
#include <unordered_map>
#include <vector>

#include "Vpc_sys.h"
#include "Vpc_sys___024root.h"
#include "verilated.h"

static const double CLK_HZ = 32e6;      // clk, the machine's
static const double VID_HZ = 25.2e6;    // clk_vid, the dot clock
static uint64_t now;        // clocks (clk)
static uint64_t vnow;       // clk_vid's

#include "models.h"

// ---------------------------------------------------------------------------
// SDRAM: 4 banks x 2048 rows x 256 columns x 32 bits, on the controller's
// 96 MHz clock (clk_mem). step() at each rising edge, before it: the command
// on the pins is what the edge before left (the SDRAM takes it at this
// edge, as far as the model goes); it returns the data on DQ around this
// edge: a READ's word, CAS latency 2, at the second edge after the one that
// took it (and the half clock after: mem_until), and only then.
struct Sdram {
	std::vector<uint32_t> mem = std::vector<uint32_t>(1 << 21);
	bool mode_set = false;
	bool open[4] = {};
	int row[4] = {};
	// In clk_mem clocks: when each bank may next take ACTIVE, READ/WRITE,
	// PRECHARGE; any ACTIVE (tRRD), anything (tRFC, tMRD)
	int64_t t = 0, bank_free[4] = {}, rw_ok[4] = {}, pre_ok[4] = {}, act_any = 0, all_free = 0;
	int64_t last_read = -100;
	uint32_t pipe_data[3] = {};
	bool pipe_valid[3] = {};
	uint64_t reads = 0, writes = 0, refreshes = 0, errors = 0;

	Sdram()
	{
		uint32_t x = 0x12345678;    // power-up contents: anything
		for (auto &w : mem) {
			x = x * 1664525u + 1013904223u;
			w = x;
		}
	}
	void error(const char *what)
	{
		if (errors++ < 20)
			printf("sdram: ERROR at clock %llu (mem %lld): %s\n", (unsigned long long)now, (long long)t, what);
	}
	uint32_t step(Vpc_sys *d)
	{
		t++;
		pipe_valid[0] = pipe_valid[1];
		pipe_data[0] = pipe_data[1];
		pipe_valid[1] = pipe_valid[2];
		pipe_data[1] = pipe_data[2];
		pipe_valid[2] = false;
		int cmd = d->sd_cmd, ba = d->sd_ba, a = d->sd_a;
		switch (cmd) {
		case 0b0111:    // NOP
			break;
		case 0b0000:    // mode register
			if (open[0] || open[1] || open[2] || open[3])
				error("MODE REGISTER SET with a bank open");
			if (a != 0x020)
				error("mode register is not CL 2, burst length 1");
			mode_set = true;
			all_free = t + 2;
			break;
		case 0b0010:    // precharge (tRAS since ACTIVE, tWR since a WRITE)
			for (int b = 0; b < 4; b++)
				if ((a & 0x400) || b == ba) {
					if (open[b] && t < pre_ok[b])
						error("PRECHARGE too soon (tRAS or tWR)");
					if (open[b])
						bank_free[b] = std::max(bank_free[b], t + 2);       // tRP
					open[b] = false;
				}
			break;
		case 0b0001:    // refresh
			for (int b = 0; b < 4; b++)
				if (open[b] || t < bank_free[b])
					error("REFRESH with a bank open or precharging");
			if (t < all_free)
				error("REFRESH too soon");
			all_free = t + 7;       // tRFC 60 ns
			refreshes++;
			break;
		case 0b0011:    // active
			if (!mode_set)
				error("ACTIVE before the mode register is set");
			if (open[ba])
				error("ACTIVE to an open bank");
			if (t < bank_free[ba] || t < all_free)
				error("ACTIVE too soon (tRP, tRC or tRFC)");
			if (t < act_any)
				error("ACTIVE too soon after another bank's (tRRD)");
			open[ba] = true;
			row[ba] = a;
			rw_ok[ba] = t + 2;      // tRCD 18 ns
			pre_ok[ba] = t + 5;     // tRAS 42 ns
			bank_free[ba] = t + 6;  // tRC 60 ns
			act_any = t + 2;        // tRRD 12 ns
			break;
		case 0b0101:    // read
		case 0b0100: {  // write
			if (!open[ba]) {
				error("READ or WRITE to a closed bank");
				break;
			}
			if (t < rw_ok[ba])
				error("READ or WRITE too soon after ACTIVE (tRCD)");
			bool ap = a & 0x400;    // (without it the row stays open)
			uint32_t addr = (uint32_t)ba << 19 | (uint32_t)row[ba] << 8 | (a & 0xff);
			if (cmd == 0b0101) {
				pipe_valid[2] = true;
				pipe_data[2] = mem[addr];
				reads++;
				last_read = t;
				if (ap)
					error("READ with auto-precharge (not used)");
				pre_ok[ba] = std::max(pre_ok[ba], t + 1);
			} else {
				if (!d->sd_dq_oe)
					error("WRITE without data on the pins");
				if (t - last_read <= 3)
					error("WRITE while a READ's data is on DQ");
				uint32_t m = 0;
				for (int i = 0; i < 4; i++)
					if (!(d->sd_dqm >> i & 1))
						m |= 0xffu << (8 * i);
				mem[addr] = (mem[addr] & ~m) | (d->sd_dq_out & m);
				writes++;
				if (ap)
					error("WRITE with auto-precharge (not used)");
				pre_ok[ba] = std::max(pre_ok[ba], t + 2);   // tWR
			}
			break;
		}
		default:
			error("unknown command");
		}
		return pipe_valid[0] ? pipe_data[0] : 0xdeadbeef ^ (uint32_t)t;
	}
};

// ---------------------------------------------------------------------------
// SPI flash: READ (03h) from the image at FLASH_BASE
struct Flash {
	std::vector<uint8_t> image;
	uint32_t base = 0x100000;
	int bits = 0, sck_d = 0;
	uint32_t sh = 0, addr = 0;
	uint64_t total = 0;
	bool reading = false;
	uint8_t out = 0xff;
	int out_bit = 0;

	void step(Vpc_sys *d)
	{
		if (d->flash_cs_n) {
			bits = 0;
			reading = false;
			d->flash_miso = 1;
			sck_d = d->flash_clk;
			return;
		}
		if (d->flash_clk && !sck_d) {           // rising: MOSI
			sh = sh << 1 | (d->flash_mosi & 1);
			bits++;
			if (!reading && bits == 32) {
				if ((sh >> 24) != 0x03)
					printf("flash: command %02x?\n", sh >> 24);
				addr = sh & 0xffffff;
				reading = true;
				out_bit = 0;
			}
		}
		if (!d->flash_clk && sck_d && reading) {    // falling: the next bit out
			if (out_bit == 0) {
				uint32_t o = addr - base;
				out = addr >= base && o < image.size() ? image[o] : 0xff;
				addr++;
				total++;
				out_bit = 8;
			}
			out_bit--;
			d->flash_miso = out >> out_bit & 1;
		}
		sck_d = d->flash_clk;
	}
};

// ---------------------------------------------------------------------------
// The monitor: frames from the sync pulses, a dot a clock
struct Monitor {
	static const int W = 800, H = 600;
	std::vector<uint8_t> fb = std::vector<uint8_t>(W * H * 3);
	int x = 0, y = 0, hs_d = 0, vs_d = 0;
	int min_x = W, max_x = 0, min_y = H, max_y = 0;
	int frames = 0, lines = 0, line_clocks = 0, last_line_clocks = 0, last_lines = 0;
	int last_w = 0, last_h = 0;
	uint64_t last_vs = 0;
	double hz = 0;
	std::string dir;
	int every = 30;

	void save(const std::string &path)
	{
		int w = max_x >= min_x ? max_x - min_x + 1 : 0, h = max_y >= min_y ? max_y - min_y + 1 : 0;
		if (w <= 0 || h <= 0)
			return;
		FILE *f = fopen(path.c_str(), "wb");
		if (!f)
			return;
		fprintf(f, "P6\n%d %d\n255\n", w, h);
		for (int j = min_y; j <= max_y; j++)
			fwrite(&fb[(j * W + min_x) * 3], 3, w, f);
		fclose(f);
	}
	void step(Vpc_sys *d)
	{
		line_clocks++;
		if (!d->vid_blank && x < W && y < H) {
			uint32_t c = d->vid_rgb;
			uint8_t *p = &fb[(y * W + x) * 3];
			p[0] = c >> 16;
			p[1] = c >> 8;
			p[2] = c;
			if (x < min_x) min_x = x;
			if (x > max_x) max_x = x;
			if (y < min_y) min_y = y;
			if (y > max_y) max_y = y;
		}
		x++;
		if (d->vid_hs && !hs_d) {
			x = 0;
			y++;
			lines++;
			last_line_clocks = line_clocks;
			line_clocks = 0;
		}
		if (d->vid_vs && !vs_d) {
			frames++;
			last_w = max_x >= min_x ? max_x - min_x + 1 : 0;
			last_h = max_y >= min_y ? max_y - min_y + 1 : 0;
			last_lines = lines;
			if (last_vs)
				hz = VID_HZ / double(vnow - last_vs);
			last_vs = vnow;
			if (!dir.empty() && frames % every == 0) {
				char name[64];
				snprintf(name, sizeof name, "/frame%05d.ppm", frames);
				save(dir + name);
			}
			if (!dir.empty())
				save(dir + "/last.ppm");
			y = 0;
			lines = 0;
			min_x = W; max_x = 0; min_y = H; max_y = 0;
		}
		hs_d = d->vid_hs;
		vs_d = d->vid_vs;
	}
};

// ---------------------------------------------------------------------------
// The HDMI signal, checked from the three channels' TMDS characters alone,
// as a sink reads it: control periods, preambles, guard bands, the picture
// (which has to be the VGA's, pixel for pixel), the data islands and their
// packets (error correction codes; the sound's samples have to be the
// machine's, in order).
struct HdmiCheck {
	enum { CTL, VGUARD, VIDEO, IGUARD1, ISLAND, IGUARD2 } st = CTL;
	int n = 0;                  // pixels in this state
	int pre_ctl = -1, pre_n = 0;    // the control period's CTL3-0 and for how long
	int ctl_run = 0;
	uint64_t errors = 0, video_px = 0, islands = 0, packets = 0, frames = 0;
	uint64_t types[256] = {};
	std::vector<uint32_t> ref;  // the VGA's pixels not seen yet
	size_t ref_pos = 0;
	std::vector<uint32_t> aud;  // the machine's samples not seen yet
	size_t aud_pos = 0;
	uint64_t aud_seen = 0, aud_dropped = 0;
	uint8_t hdr[4], sub[4][8];
	int ipx = 0;
	uint32_t acr_n = 0, acr_cts = 0;
	int vs_d = -1;

	void error(const char *what)
	{
		if (errors++ < 20)
			printf("hdmi: ERROR at dot clock %llu: %s\n", (unsigned long long)vnow, what);
	}
	static int control(unsigned q)
	{
		switch (q) {
		case 0b1101010100: return 0;
		case 0b0010101011: return 1;
		case 0b0101010100: return 2;
		case 0b1010101011: return 3;
		}
		return -1;
	}
	static int terc4(unsigned q)
	{
		static const unsigned t[16] = {
			0b1010011100, 0b1001100011, 0b1011100100, 0b1011100010, 0b0101110001, 0b0100011110,
			0b0110001110, 0b0100111100, 0b1011001100, 0b0100111001, 0b0110011100, 0b1011000110,
			0b1010001110, 0b1001110001, 0b0101100011, 0b1011000011};
		for (int i = 0; i < 16; i++)
			if (t[i] == q)
				return i;
		return -1;
	}
	static unsigned video(unsigned q)
	{
		unsigned d = q & 0xff;
		if (q & 0x200)
			d ^= 0xff;
		unsigned o = d & 1;
		for (int i = 1; i < 8; i++) {
			unsigned b = (d >> i ^ d >> (i - 1)) & 1;
			if (!(q & 0x100))
				b ^= 1;
			o |= b << i;
		}
		return o;
	}
	static uint8_t ecc(const uint8_t *p, int len)
	{
		uint8_t e = 0;
		for (int i = 0; i < len; i++)
			for (int b = 0; b < 8; b++) {
				int fb = (e ^ p[i] >> b) & 1;
				e >>= 1;
				if (fb)
					e ^= 0x83;
			}
		return e;
	}
	void packet()
	{
		packets++;
		types[hdr[0]]++;
		if (ecc(hdr, 3) != hdr[3])
			error("a packet header's error correction code is wrong");
		for (int k = 0; k < 4; k++)
			if (ecc(sub[k], 7) != sub[k][7])
				error("a subpacket's error correction code is wrong");
		if (hdr[0] == 0x01) {
			acr_cts = (sub[0][1] & 0x0f) << 16 | sub[0][2] << 8 | sub[0][3];
			acr_n = (sub[0][4] & 0x0f) << 16 | sub[0][5] << 8 | sub[0][6];
		} else if (hdr[0] == 0x02) {
			for (int k = 0; k < 4; k++) {
				if (!(hdr[1] >> k & 1))
					continue;
				uint32_t l = sub[k][1] | sub[k][2] << 8, r = sub[k][4] | sub[k][5] << 8;
				// (samples are dropped while there is no picture to
				// carry them: this one is the next of the machine's
				// with its value)
				size_t j = aud_pos;
				while (j < aud.size() && aud[j] != (r << 16 | l))
					j++;
				if (j == aud.size())
					error("a sound sample the machine did not make");
				else {
					aud_dropped += j - aud_pos;
					aud_pos = j + 1;
				}
				aud_seen++;
			}
		} else if (hdr[0] == 0x82 || hdr[0] == 0x84) {
			// InfoFrames: the bytes (header and the length's worth of
			// payload with its checksum) add up to 0
			unsigned sum = hdr[0] + hdr[1] + hdr[2];
			int len = hdr[2];
			for (int i = 0; i <= len; i++)
				sum += sub[i / 7][i % 7];
			if (sum & 0xff)
				error("an InfoFrame's checksum is wrong");
		}
	}
	// A pixel: the VGA's side (for reference) and the TMDS characters
	void step(Vpc_sys *d, bool audio)
	{
		if (!d->vid_blank && !d->machine_rst)
			ref.push_back(d->vid_rgb);
		if (d->aud_valid && !d->machine_rst)
			aud.push_back((uint32_t)d->aud_r << 16 | d->aud_l);
		unsigned q[3] = {d->tmds[0], d->tmds[1], d->tmds[2]};
		int c0 = control(q[0]), c1 = control(q[1]), c2 = control(q[2]);
		n++;
		switch (st) {
		case CTL:
			if (c0 >= 0) {
				if (c1 < 0 || c2 < 0)
					error("control on channel 0 only");
				int ctl = c1 | c2 << 2;
				if (ctl == pre_ctl)
					pre_n++;
				else {
					pre_ctl = ctl;
					pre_n = 1;
				}
				ctl_run++;
				if (vs_d == 0 && (c0 >> 1) == 1)
					frames++;
				vs_d = c0 >> 1;
				break;
			}
			// Not control: a guard band, of the kind the preamble said
			if (!audio) {
				st = VIDEO;         // DVI: the picture follows directly
				n = 1;
				goto video_px;
			}
			if (pre_n < 8)
				error("a guard band without 8 pixels of preamble");
			if (ctl_run < 12)
				error("a control period shorter than 12 pixels");
			if (pre_ctl == 0b0001) {
				st = VGUARD;
				n = 1;
				if (q[0] != 0b1011001100 || q[1] != 0b0100110011 || q[2] != 0b1011001100)
					error("a wrong video guard band");
			} else if (pre_ctl == 0b0101) {
				st = IGUARD1;
				n = 1;
				if (q[1] != 0b0100110011 || q[2] != 0b0100110011 || (terc4(q[0]) & 0xc) != 0xc)
					error("a wrong data island guard band");
			} else {
				error("something else than control without a preamble");
				st = VIDEO;
			}
			ctl_run = 0;
			break;
		case VGUARD:
			if (q[0] != 0b1011001100 || q[1] != 0b0100110011 || q[2] != 0b1011001100)
				error("a wrong video guard band");
			if (n == 2) {
				st = VIDEO;
				n = 0;
			}
			break;
		case VIDEO:
		video_px:
			if (c0 >= 0 && c1 >= 0 && c2 >= 0) {
				st = CTL;
				pre_ctl = c1 | c2 << 2;
				pre_n = 1;
				ctl_run = 1;
				break;
			}
			{
				uint32_t rgb = video(q[2]) << 16 | video(q[1]) << 8 | video(q[0]);
				video_px++;
				if (ref_pos >= ref.size())
					error("a picture pixel the VGA did not make");
				else if (ref[ref_pos++] != rgb)
					error("a picture pixel differs from the VGA's");
				if (ref_pos > 4096) {
					ref.erase(ref.begin(), ref.begin() + ref_pos);
					ref_pos = 0;
				}
			}
			break;
		case IGUARD1:
			if (q[1] != 0b0100110011 || q[2] != 0b0100110011 || (terc4(q[0]) & 0xc) != 0xc)
				error("a wrong data island guard band");
			if (n == 2) {
				st = ISLAND;
				n = 0;
				ipx = 0;
				islands++;
			}
			break;
		case ISLAND: {
			int t0 = terc4(q[0]), t1 = terc4(q[1]), t2 = terc4(q[2]);
			if (t0 < 0 || t1 < 0 || t2 < 0) {
				error("a data island character that is not TERC4");
				st = CTL;
				break;
			}
			if (ipx == 0) {
				memset(hdr, 0, sizeof hdr);
				memset(sub, 0, sizeof sub);
			}
			hdr[ipx / 8] |= (t0 >> 2 & 1) << (ipx % 8);
			for (int k = 0; k < 4; k++) {
				sub[k][ipx / 4] |= (t1 >> k & 1) << (ipx % 4 * 2);
				sub[k][ipx / 4] |= (t2 >> k & 1) << (ipx % 4 * 2 + 1);
			}
			if (++ipx == 32) {
				packet();
				ipx = 0;
				st = IGUARD2;       // (one packet an island here)
				n = 0;
			}
			break;
		}
		case IGUARD2:
			if (q[1] != 0b0100110011 || q[2] != 0b0100110011 || (terc4(q[0]) & 0xc) != 0xc)
				error("a wrong data island guard band (trailing)");
			if (n == 2) {
				st = CTL;
				pre_ctl = -1;
				pre_n = 0;
				ctl_run = 0;
			}
			break;
		}
		if (aud_pos > 4096) {
			aud.erase(aud.begin(), aud.begin() + aud_pos);
			aud_pos = 0;
		}
	}
};

// ---------------------------------------------------------------------------
// A USB keyboard typing text: reports with one key (and Shift) held, then
// none
struct Keyboard {
	std::string text;
	uint64_t at = 0;
	size_t pos = 0;
	int phase = 0;
	uint64_t next = 0;
	bool pulse = false;     // a report went out last clock

	void unpulse(Vpc_sys *d)
	{
		if (pulse) {
			d->rpt_valid = 0;
			pulse = false;
		}
	}

	static bool usage(char c, uint8_t &u, bool &shift)
	{
		shift = false;
		if (c >= 'a' && c <= 'z') { u = 4 + c - 'a'; return true; }
		if (c >= 'A' && c <= 'Z') { u = 4 + c - 'A'; shift = true; return true; }
		if (c >= '1' && c <= '9') { u = 0x1e + c - '1'; return true; }
		switch (c) {
		case '0': u = 0x27; return true;
		case '\n': u = 0x28; return true;
		case 27: u = 0x29; return true;
		case ' ': u = 0x2c; return true;
		case '-': u = 0x2d; return true;
		case '=': u = 0x2e; return true;
		case '\\': u = 0x31; return true;
		case ';': u = 0x33; return true;
		case ':': u = 0x33; shift = true; return true;
		case ',': u = 0x36; return true;
		case '.': u = 0x37; return true;
		case '/': u = 0x38; return true;
		case '*': u = 0x25; shift = true; return true;
		case '>': u = 0x37; shift = true; return true;
		case '<': u = 0x36; shift = true; return true;
		case '_': u = 0x2d; shift = true; return true;
		}
		return false;
	}
	void step(Vpc_sys *d)
	{
		d->typ = 1;         // a keyboard on port 0
		if (pos >= text.size() || now < at || now < next)
			return;
		d->rpt_valid = 0;
		uint8_t u;
		bool shift;
		if (text[pos] == '|') {     // half a second's pause
			next = now + (uint64_t)(CLK_HZ * 0.5);
			pos++;
			return;
		}
		if (!usage(text[pos], u, shift)) {
			pos++;
			return;
		}
		uint64_t r = 0;
		pulse = true;
		if (phase == 0)
			r = (uint64_t)(shift ? 0x02 : 0) | (uint64_t)u << 16;
		d->rpt = r;
		d->rpt_port = 0;
		d->rpt_valid = 1;
		next = now + (uint64_t)(CLK_HZ * 0.03);     // 30 ms down, 30 ms up
		if (phase == 1)
			pos++;
		phase ^= 1;
	}
};

// clk_mem (96 MHz: three a clk, as on the board, from the same PLL: every
// third rising edge is clk's, evaluated with it, as the bridge's
// synchronous crossing needs) alongside clk: mem_n counts its half clocks
// (rising edges even; clk's rising edge at mem_n = 6 * now). The IDDRs: their
// falling edge sample of DQ (the controller's, H = 7) comes on sd_q1 after
// the next rising edge (sd_q0, the rising edge's before it, is garbage
// here, so that a wrong H shows).
static const double PS_CLK = 1e12 / CLK_HZ, PS_VID = 1e12 / VID_HZ;
static uint64_t mem_n;
static uint32_t dq_prev;
static int md_wait = -1, md_last;
static uint64_t md_hist[32];
static void mem_edge(Vpc_sys *d, Sdram &sdram, bool with_clk)
{
	if (!(mem_n & 1)) {
		uint32_t dq = d->rst ? 0 : sdram.step(d);
		d->clk_mem = 1;
		if (with_clk)
			d->clk = 1;
		d->eval();
		if (getenv("MDHIST")) {
			auto *r = d->rootp;
			if (md_wait >= 0) {
				md_wait++;
				if (r->pc_sys__DOT__md_take) {
					md_hist[std::min(md_wait, 31)]++;
					md_last = md_wait;
					md_wait = -1;
				}
			}
			if (r->pc_sys__DOT__md_req)
				md_wait = 0;
			static long t0 = getenv("MDT") ? atol(getenv("MDT")) : -1;
			if (t0 >= 0 && (long)now >= t0 - 8 && (long)now <= t0 + 2)
				printf("mem %llu clk %llu: dreq %d take %d greq %d gwe %d ga %06x qv %d done %d cmd %x ba %d a %03x st %d\n",
				       (unsigned long long)mem_n / 2, (unsigned long long)now, r->pc_sys__DOT__md_req,
				       r->pc_sys__DOT__md_take, r->pc_sys__DOT__mg_req, r->pc_sys__DOT__mg_we, r->pc_sys__DOT__mg_a,
				       r->pc_sys__DOT__mg_qv, r->pc_sys__DOT__mg_done, d->sd_cmd, d->sd_ba, d->sd_a,
				       r->pc_sys__DOT__ram__DOT__st);
		}
		// (where the board has it: the falling edge's sample, h = 7)
		d->sd_q1 = dq_prev;
		d->sd_q0 = ~dq_prev ^ 0x5a5a5a5au;
		dq_prev = dq;
	} else {
		// (no logic on clk_mem's falling edge: it is set without an
		// evaluation, Verilator's record of the clock with it, so
		// that the next rising edge is seen as one)
		d->clk_mem = 0;
		d->rootp->__Vtrigprevexpr___TOP__clk_mem__0 = 0;
	}
	mem_n++;
}
// (its edges before half clock n)
static void mem_until(Vpc_sys *d, Sdram &sdram, uint64_t n)
{
	while (mem_n < n)
		mem_edge(d, sdram, false);
}

// clk_vid (25.2 MHz, unrelated to clk) alongside: its edges up to time ps;
// the monitor and the HDMI check on its rising edges, and the display's
// fetches timed: clocks from disp_req to disp_valid (the VGA takes up to 5)
static double vid_t = PS_VID / 3;
static bool vid_hi = false;
static uint64_t disp_n, disp_late, disp_hist[16];
static int disp_wait = -1;
template <class M, class H>
static void vid_until(Vpc_sys *d, M &mon, H &hdmi, double ps)
{
	auto *r0 = d->rootp;
	while (vid_t < ps) {
		vid_hi = !vid_hi;
		if (vid_hi) {
			if (disp_wait >= 0) {
				disp_wait++;
				if (r0->pc_sys__DOT__disp_valid) {
					disp_hist[std::min(disp_wait, 15)]++;
					if (disp_wait > 5) {
						disp_late++;
						if (getenv("MDHIST"))
							printf("late display fetch at clock %llu: %d dot clocks, last controller %d\n",
							       (unsigned long long)now, disp_wait, md_last);
					}
					disp_wait = -1;
				}
			}
			if (r0->pc_sys__DOT__disp_req) {
				disp_n++;
				disp_wait = 0;
			}
			d->clk_vid = 1;
			d->eval();
			vnow++;
			mon.step(d);
			if (!d->rst)
				hdmi.step(d, true);
		} else {
			d->clk_vid = 0;
			d->eval();
		}
		vid_t += PS_VID / 2;
	}
}

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	setvbuf(stdout, nullptr, _IOLBF, 0);
	std::string rom, sd, frames, keys;
	double ms = 1000, keys_at = 0, trace_from = 0;
	bool ram_log = false, trace = false, sdsc = false, sd_save = false, no_flash = false, fast_rom = false, warm = false, sd_log = false, irq_log = false, pty = false, dma_log = false;
	int sd_access = 3, nips = 0;
	bool regs = false, profile = false;
	uint32_t utrace_at = 0; int utrace_n = 0; bool utrace_on = false;
	std::map<uint64_t, std::pair<uint64_t, uint64_t>> prof;   // (cs, eip) -> (count, clocks)
	uint64_t prof_last = 0, prof_key = ~0ull;
	int trap_ah = -1, trap_cx = 0, trap_cx_max = 0xffff, trap_n = 0;
	std::deque<std::string> ipregs;
	unsigned watch_lo = 1, watch_hi = 0;
	std::string pty_link;
	int every = 30;
	for (int i = 1; i < argc; i++) {
		std::string a = argv[i];
		auto val = [&]() -> const char * { return i + 1 < argc ? argv[++i] : ""; };
		if (a == "--rom") rom = val();
		else if (a == "--sd") sd = val();
		else if (a == "--sdsc") sdsc = true;
		else if (a == "--sd-access" && i + 1 < argc) sd_access = atoi(argv[++i]);
		else if (a == "--sd-save") sd_save = true;
		else if (a == "--ms") ms = atof(val());
		else if (a == "--frames") frames = val();
		else if (a == "--every") every = atoi(val());
		else if (a == "--keys") keys = val();
		else if (a == "--keys-at") keys_at = atof(val());
		else if (a == "--trace") trace = true;
		else if (a == "--ram-log") ram_log = true;
		else if (a == "--trace-from") trace_from = atof(val());
		else if (a == "--ips") nips = atoi(val());
		else if (a == "--regs") regs = true;
		else if (a == "--profile") profile = true;
		else if (a == "--utrace") { utrace_at = strtoul(val(), nullptr, 16); utrace_n = atoi(val()); utrace_on = utrace_at == 0; }
		else if (a == "--trap-ah") trap_ah = strtol(val(), nullptr, 16);
		else if (a == "--trap-cx") trap_cx = strtol(val(), nullptr, 16);
		else if (a == "--trap-cx-max") trap_cx_max = strtol(val(), nullptr, 16);
		else if (a == "--watch" && i + 2 < argc) { watch_lo = strtoul(argv[++i], nullptr, 16); watch_hi = strtoul(argv[++i], nullptr, 16); }
		else if (a == "--no-flash") no_flash = true;
		else if (a == "--fast-rom") fast_rom = true;
		else if (a == "--pty") pty = true;
		else if (a == "--pty-link") pty_link = val();
		else if (a == "--warm") warm = true;
		else if (a == "--sd-log") sd_log = true;
		else if (a == "--irq-log") irq_log = true;
		else if (a == "--dma-log") dma_log = true;
		else if (a[0] != '+') {
			fprintf(stderr, "unknown option %s\n", a.c_str());
			return 2;
		}
	}
	auto load = [](const std::string &path, std::vector<uint8_t> &v) {
		FILE *f = fopen(path.c_str(), "rb");
		if (!f) {
			perror(path.c_str());
			exit(1);
		}
		fseek(f, 0, SEEK_END);
		v.resize(ftell(f));
		fseek(f, 0, SEEK_SET);
		if (fread(v.data(), 1, v.size(), f) != v.size())
			exit(1);
		fclose(f);
	};

	auto *d = new Vpc_sys;
	Sdram sdram;
	Flash flash;
	SdCard card;
	Monitor mon;
	HdmiCheck hdmi;
	Keyboard kbd;
	if (!rom.empty() && !no_flash)
		load(rom, flash.image);
	if (fast_rom && flash.image.size() >= 8 + 0x40000) {
		for (uint32_t i = 0; i < 0x40000; i++) {
			uint32_t a = 0xc0000 + i, sh = (a & 3) * 8;
			sdram.mem[a >> 2] = (sdram.mem[a >> 2] & ~(0xffu << sh)) | (uint32_t)flash.image[8 + i] << sh;
		}
	} else
		fast_rom = false;
	if (!sd.empty()) {
		load(sd, card.image);
		card.image.resize((card.image.size() + 512 * 1024 - 1) / (512 * 1024) * (512 * 1024));
	} else
		card.present = false;
	card.sdhc = !sdsc;
	card.access = sd_access;
	card.log = sd_log;
	// A warm boot: 1234h at 0040:0072, as Ctrl-Alt-Del leaves it, so the
	// BIOS skips its memory test
	if (warm)
		sdram.mem[0x472 >> 2] = (sdram.mem[0x472 >> 2] & 0x0000ffff) | 0x12340000;
	mon.dir = frames;
	mon.every = every;
	// "\n" and "\e" in the text
	for (size_t i = 0; i < keys.size(); i++) {
		if (keys[i] == '\\' && i + 1 < keys.size()) {
			i++;
			kbd.text += keys[i] == 'n' ? '\n' : keys[i] == 'e' ? 27 : keys[i];
		} else
			kbd.text += keys[i];
	}
	kbd.at = (uint64_t)(keys_at * 1e-3 * CLK_HZ);

	d->rst = 1;
	d->clk = 0;
	d->clk_mem = 0;
	d->clk_vid = 0;
	d->flash_miso = 1;
	d->sdc_miso = 1;
	d->uart_rx = 1;
	d->typ = 1;
	Serial ser;
	if (pty && !ser.open_pty(pty_link)) {
		fprintf(stderr, "no pseudo-terminal\n");
		return 2;
	}
	uint64_t end = (uint64_t)(ms * 1e-3 * CLK_HZ);
	int post = -1;
	bool was_reset = true;
	uint64_t cycles = 0, samples = 0, insts = 0, dma_reads = 0, dma_sum = 0;
	uint64_t trace_at = (uint64_t)(trace_from * 1e-3 * CLK_HZ);
	std::string e9;
	std::deque<uint64_t> ips;
	auto *r0 = d->rootp;
	for (now = 0; now < end; now++) {
		if (now == 20)
			d->rst = 0;
		if (fast_rom && d->sdram_ready && r0->pc_sys__DOT__loader__DOT__st == 0) {
			r0->pc_sys__DOT__loader__DOT__st = 5;     // S_DONE
			fast_rom = false;
		}
		if (kbd.pulse)
			kbd.unpulse(d);
		else
			kbd.step(d);
		mem_until(d, sdram, 6 * now);
		vid_until(d, mon, hdmi, (double)now * PS_CLK);
		mem_edge(d, sdram, true);           // (clk's rising edge with clk_mem's)
		// (the models see what the rising edge left on the pins)
		flash.step(d);
		card.step(d);
		ser.step(d);
		if (d->machine_rst != was_reset) {
			was_reset = d->machine_rst;
			printf("[%8.3f ms] machine %s reset (ROM loader: %s; card: %s)\n", now / CLK_HZ * 1e3,
			       was_reset ? "in" : "out of", d->rom_error ? "no ROMs" : "done",
			       d->card_ok ? "ready" : "none");
		}
		if (!d->machine_rst) {
			if (d->post_code != post) {
				post = d->post_code;
				printf("[%8.3f ms] POST %02x\n", now / CLK_HZ * 1e3, post);
			}
			if (d->e9_valid) {
				if (d->e9_data == '\n') {
					printf("E9: %s\n", e9.c_str());
					e9.clear();
				} else
					e9 += (char)d->e9_data;
			}
			if (r0->pc_sys__DOT__pc__DOT__c_req && r0->pc_sys__DOT__pc__DOT__c_ack) {
				cycles++;
				bool io = r0->pc_sys__DOT__pc__DOT__c_io, we = r0->pc_sys__DOT__pc__DOT__c_we;
				bool inta = r0->pc_sys__DOT__pc__DOT__c_inta, code = r0->pc_sys__DOT__pc__DOT__c_code;
				uint32_t a = r0->pc_sys__DOT__pc__DOT__c_addr;
				bool watched = watch_lo <= watch_hi && !io && !inta && a + 3 >= watch_lo && a <= watch_hi;
				if ((trace && now >= trace_at) || watched) {
					const char *n = inta ? "INTA" : io ? (we ? "IOW" : "IOR") : code ? "CODE" : we ? "MEMW" : "MEMR";
					printf("%10llu %-4s %08x %x %08x\n", (unsigned long long)now, n, a,
					       r0->pc_sys__DOT__pc__DOT__c_be,
					       we ? r0->pc_sys__DOT__pc__DOT__c_wd : r0->pc_sys__DOT__pc__DOT__c_rd);
				}
			}
			if (r0->pc_sys__DOT__c_aud_valid)  // (the machine's, on clk)
				samples++;
			if (irq_log) {
				static int irq_d = -1;
				auto *r = d->rootp;
				if (r->pc_sys__DOT__pc__DOT__irq != irq_d) {
					irq_d = r->pc_sys__DOT__pc__DOT__irq;
					printf("[%9.3f ms] irq %02x\n", now / CLK_HZ * 1e3, irq_d);
				}
			}
			{
				// DMA reads for the Sound Blaster: their bytes counted
				auto *r = d->rootp;
				static bool pend_d = false;
				bool pend = r->pc_sys__DOT__pc__DOT__dma_rd_pend;
				if (dma_log) {
					static int sig_d = -1;
					int sig = r->pc_sys__DOT__pc__DOT__sb_drq | r->pc_sys__DOT__pc__DOT__dma_ch1 << 1 |
					          r->pc_sys__DOT__pc__DOT__dma_go_rd << 2 | r->pc_sys__DOT__pc__DOT__dma_go_wr << 3 |
					          pend << 4;
					if (sig != sig_d && r->pc_sys__DOT__pc__DOT__sb_drq | (sig_d & 1)) {
						printf("[%9.3f ms] drq %d dack %d go_rd %d go_wr %d pend %d\n", now / CLK_HZ * 1e3,
						       sig & 1, sig >> 1 & 1, sig >> 2 & 1, sig >> 3 & 1, sig >> 4 & 1);
					}
					sig_d = sig;
				}
				if (pend_d && !pend) {
					dma_reads++;
					dma_sum += r->pc_sys__DOT__pc__DOT__dma_byte;
				}
				pend_d = pend;
			}
			if (utrace_on && utrace_n > 0) {
				auto *c = r0;
				int upc = c->pc_sys__DOT__pc__DOT__cpu__DOT__upc;
				const char *best = "?"; int ba = -1;
				for (int i = 0; ulabels[i].name; i++)
					if (ulabels[i].addr <= upc && ulabels[i].addr > ba) { ba = ulabels[i].addr; best = ulabels[i].name; }
				printf("ut %10llu %03x %s+%d%s fuse=%d safe=%d av=%d fp=%08x opt_a=%03x opt_v=%d fb=%02x req=%d ack=%d code=%d we=%d a=%06x\n", (unsigned long long)now,
				       upc, best, upc - ba, d->dbg_inst ? " NEWINST" : "",
				       c->pc_sys__DOT__pc__DOT__cpu__DOT__fuse, c->pc_sys__DOT__pc__DOT__cpu__DOT__fp_safe,
				       c->pc_sys__DOT__pc__DOT__cpu__DOT__avail,
				       c->pc_sys__DOT__pc__DOT__cpu__DOT__fp, c->pc_sys__DOT__pc__DOT__cpu__DOT__opt_a,
				       c->pc_sys__DOT__pc__DOT__cpu__DOT__opt_v,
				       c->pc_sys__DOT__pc__DOT__cpu__DOT__pq[c->pc_sys__DOT__pc__DOT__cpu__DOT__fp & 7],
				       c->pc_sys__DOT__pc__DOT__c_req, c->pc_sys__DOT__pc__DOT__c_ack,
				       c->pc_sys__DOT__pc__DOT__c_code, c->pc_sys__DOT__pc__DOT__c_we,
				       c->pc_sys__DOT__pc__DOT__c_addr & 0xffffff);
				utrace_n--;
			}
			if (d->dbg_inst) {
				insts++;
				if (utrace_n > 0 && !utrace_on && (utrace_at == 0 || r0->pc_sys__DOT__dbg_fetch == utrace_at))
					utrace_on = true;
				if (profile) {
					auto &rf = r0->pc_sys__DOT__pc__DOT__cpu__DOT__rf;
					uint32_t fp = r0->pc_sys__DOT__pc__DOT__cpu__DOT__fp;
					if (prof_key != ~0ull) {
						auto &e = prof[prof_key];
						e.first++;
						e.second += now - prof_last;
					}
					prof_key = (uint64_t)(rf[9] & 0xffff) << 32 | (uint32_t)(fp - rf[17]);
					prof_last = now;
				}
				if (ram_log) {
					static uint32_t last_page = 0xffffffff;
					uint32_t f = r0->pc_sys__DOT__dbg_fetch;
					if ((f >> 12) != last_page && f < 0xa0000) {
						printf("[%9.3f ms] code at %08x\n", now / CLK_HZ * 1e3, f);
					}
					last_page = f < 0xa0000 ? f >> 12 : 0xffffffff;
				}
				if (trap_ah >= 0 && trap_n < 40) {
					auto &rf = r0->pc_sys__DOT__pc__DOT__cpu__DOT__rf;
					if (((rf[0] >> 8) & 0xff) == (uint32_t)trap_ah && (rf[1] & 0xffff) >= (uint32_t)trap_cx && (rf[1] & 0xffff) <= (uint32_t)trap_cx_max) {
						trap_n++;
						printf("[%9.3f ms] trap %04x:%08x a=%08x c=%08x d=%08x b=%08x sp=%08x bp=%08x si=%08x di=%08x"
						       " es=%04x ds=%04x ss=%04x pe=%d\n", now / CLK_HZ * 1e3, rf[9] & 0xffff,
						       r0->pc_sys__DOT__pc__DOT__cpu__DOT__fp - rf[17], rf[0], rf[1], rf[2], rf[3],
						       rf[4], rf[5], rf[6], rf[7], rf[8] & 0xffff, rf[11] & 0xffff, rf[10] & 0xffff,
						       r0->pc_sys__DOT__pc__DOT__cpu__DOT__pe);
					}
				}
				if (nips) {
					// (the CS selector, the linear address: EIP = it - CS's base)
					auto &rf = r0->pc_sys__DOT__pc__DOT__cpu__DOT__rf;
					uint32_t fp = r0->pc_sys__DOT__pc__DOT__cpu__DOT__fp;
					ips.push_back((uint64_t)(rf[9] & 0xffff) << 32 | (uint32_t)(fp - rf[17]));
					if ((int)ips.size() > nips)
						ips.pop_front();
					if (regs) {
						auto *c = r0;
						char b[600];
						snprintf(b, sizeof b,
						         " a=%08x c=%08x d=%08x b=%08x sp=%08x bp=%08x si=%08x di=%08x"
						         " es=%04x ss=%04x ds=%04x fs=%04x gs=%04x cpl=%d pe=%d vm=%d if=%d vec=%02x idt=%08x"
						         " ssb=%08x ssl=%08x ssa=%04x csl=%08x csa=%04x pg=%d",
						         rf[0], rf[1], rf[2], rf[3], rf[4], rf[5], rf[6], rf[7],
						         rf[8] & 0xffff, rf[10] & 0xffff, rf[11] & 0xffff, rf[12] & 0xffff, rf[13] & 0xffff,
						         c->pc_sys__DOT__pc__DOT__cpu__DOT__cpl, c->pc_sys__DOT__pc__DOT__cpu__DOT__pe,
						         c->pc_sys__DOT__pc__DOT__cpu__DOT__vm, c->pc_sys__DOT__pc__DOT__cpu__DOT__ifl,
						         rf[79] & 0xff, rf[42], rf[18], rf[26], rf[34] & 0xffff, rf[25], rf[33] & 0xffff,
						         c->pc_sys__DOT__pc__DOT__cpu__DOT__pg);
						ipregs.push_back(b);
						if ((int)ipregs.size() > nips)
							ipregs.pop_front();
					}
				}
			}
		}
		mem_until(d, sdram, 6 * now + 3);
		vid_until(d, mon, hdmi, ((double)now + 0.5) * PS_CLK);
		d->clk = 0;
		d->eval();
	}
	if (!e9.empty())
		printf("E9: %s\n", e9.c_str());
	for (auto &[k, e] : prof)
		printf("prof %04x:%08x %8llu %7.2f\n", (unsigned)(k >> 32), (unsigned)k,
		       (unsigned long long)e.first, (double)e.second / e.first);
	for (size_t i = 0; i < ips.size(); i++)
		printf("ip %04x:%08x%s\n", (unsigned)(ips[i] >> 32), (unsigned)ips[i],
		       i < ipregs.size() ? ipregs[i].c_str() : "");
	if (!frames.empty())
		mon.save(frames + "/last.ppm");
	printf("%.1f ms: %llu instructions, %llu CPU accesses; POST %02x\n", ms,
	       (unsigned long long)insts, (unsigned long long)cycles, post);
	if (getenv("MDHIST")) {
		printf("controller display latency:");
		for (int i = 0; i < 32; i++)
			if (md_hist[i])
				printf(" %d:%llu", i, (unsigned long long)md_hist[i]);
		printf("\n");
	}
	printf("display fetches: %llu, %llu late; clocks:", (unsigned long long)disp_n, (unsigned long long)disp_late);
	for (int i = 0; i < 16; i++)
		if (disp_hist[i])
			printf(" %d:%llu", i, (unsigned long long)disp_hist[i]);
	printf("\n");
	printf("sdram: %llu reads, %llu writes, %llu refreshes, %llu errors\n", (unsigned long long)sdram.reads,
	       (unsigned long long)sdram.writes, (unsigned long long)sdram.refreshes,
	       (unsigned long long)sdram.errors);
	printf("disk: %u sectors (the card model has %u)\n", d->rootp->pc_sys__DOT__hd_sectors,
	       card.present ? card.blocks() : 0);
	printf("flash: %llu bytes read; sd: %llu commands, %llu blocks read, %llu written, %llu errors\n",
	       (unsigned long long)flash.total, (unsigned long long)card.commands,
	       (unsigned long long)card.rd_blocks, (unsigned long long)card.wr_blocks,
	       (unsigned long long)card.errors);
	printf("video: %d frames, the last %d x %d of %d lines, %d clocks a line, %.2f Hz; sound: %llu samples\n",
	       mon.frames, mon.last_w, mon.last_h, mon.last_lines, mon.last_line_clocks, mon.hz,
	       (unsigned long long)samples);
	printf("dma: %llu channel 1 reads, their bytes' sum %04x\n", (unsigned long long)dma_reads,
	       (unsigned)(dma_sum & 0xffff));
	if (pty)
		printf("serial: %llu bytes to the PC, %llu from it\n", (unsigned long long)ser.to_pc,
		       (unsigned long long)ser.from_pc);
	printf("hdmi: %llu vertical syncs, %llu picture pixels, %llu packets (%llu sound with %llu samples, %llu dropped, %llu clock "
	       "regeneration: N %u CTS %u, %llu AVI, %llu audio InfoFrames, %llu null), %llu errors\n",
	       (unsigned long long)hdmi.frames, (unsigned long long)hdmi.video_px, (unsigned long long)hdmi.packets,
	       (unsigned long long)hdmi.types[2], (unsigned long long)hdmi.aud_seen,
	       (unsigned long long)hdmi.aud_dropped,
	       (unsigned long long)hdmi.types[1], hdmi.acr_n, hdmi.acr_cts, (unsigned long long)hdmi.types[0x82],
	       (unsigned long long)hdmi.types[0x84], (unsigned long long)hdmi.types[0],
	       (unsigned long long)hdmi.errors);
	if (sd_save && !sd.empty()) {
		FILE *f = fopen(sd.c_str(), "wb");
		if (f) {
			fwrite(card.image.data(), 1, card.image.size(), f);
			fclose(f);
		}
	}
	d->final();
	return sdram.errors || card.errors || hdmi.errors ? 1 : 0;
}
