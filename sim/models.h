// The models tb.cpp and sdw_tb.cpp share: the SD card and the board's USB
// serial port. The includer defines CLK_HZ and now (clocks) first; the
// design's ports are named as pc_sys's: sdc_clk, sdc_cs_n, sdc_mosi,
// sdc_miso; uart_rx, uart_tx, link_rate.
#pragma once

// ---------------------------------------------------------------------------
// SD card in SPI mode: CMD0, CMD8, CMD55 + ACMD41 (ready on the third),
// CMD58, CMD16, CMD9, CMD17, CMD24. Bytes go out MSB first, a bit at each
// falling SCK edge; without CS the card ignores the clock.
struct SdCard {
	std::vector<uint8_t> image;
	bool sdhc = true, present = true;
	int access = 3;                 // bytes before a read's data token
	int sck_d = 0, in_bits = 0, out_bits = 0;
	uint8_t in_byte = 0, out_byte = 0xff;
	std::vector<uint8_t> out;       // queue
	size_t out_pos = 0;
	uint8_t cmd[6];
	int cmd_n = 0;
	bool idle = true, app = false, initialised = false;
	int acmd41 = 0;
	// A write: waiting for the token, then the data
	int wr_state = 0;               // 0 none, 1 token, 2 data + CRC
	uint32_t wr_addr = 0;
	std::vector<uint8_t> wr_buf;
	uint64_t commands = 0, rd_blocks = 0, wr_blocks = 0, errors = 0;
	uint64_t clocks_cs_high = 0;
	bool log = false;
	int cs_d = 1;

	void put(uint8_t b) { out.push_back(b); }
	uint32_t blocks() const { return image.size() / 512; }
	void r1(uint8_t r)
	{
		put(0xff);      // NCR: a byte before the response
		put(r);
	}
	void command()
	{
		uint8_t c = cmd[0] & 0x3f;
		uint32_t arg = (uint32_t)cmd[1] << 24 | cmd[2] << 16 | cmd[3] << 8 | cmd[4];
		commands++;
		if (log)
			printf("[%9.3f ms] sd: CMD%d %08x crc %02x\n", now / CLK_HZ * 1e3, c, arg, cmd[5]);
		out.clear();
		out_pos = 0;
		bool a = app;
		app = false;
		if (!initialised && !(c == 0 || c == 8 || c == 55 || (a && c == 41) || c == 58)) {
			printf("sd: CMD%d before the card is initialised\n", c);
			errors++;
		}
		if (a && c == 41) {
			if (++acmd41 >= 3) {
				idle = false;
				initialised = true;
			}
			r1(idle ? 0x01 : 0x00);
			return;
		}
		switch (c) {
		case 0:
			if (cmd[5] != 0x95) {
				printf("sd: CMD0 with CRC %02x\n", cmd[5]);
				errors++;
			}
			idle = true;
			initialised = false;
			acmd41 = 0;
			r1(0x01);
			break;
		case 8:
			if (cmd[5] != 0x87) {
				printf("sd: CMD8 with CRC %02x\n", cmd[5]);
				errors++;
			}
			r1(0x01);
			put(0); put(0); put(cmd[3]); put(cmd[4]);
			break;
		case 55:
			app = true;
			r1(idle ? 0x01 : 0x00);
			break;
		case 58:
			r1(idle ? 0x01 : 0x00);
			put(sdhc ? 0xc0 : 0x80); put(0xff); put(0x80); put(0x00);
			break;
		case 16:
			if (arg != 512) {
				printf("sd: block length %u\n", arg);
				errors++;
			}
			r1(0x00);
			break;
		case 9: {
			r1(0x00);
			put(0xff);
			put(0xfe);
			uint8_t csd[16] = {};
			if (sdhc) {
				uint32_t c_size = blocks() / 1024 - 1;
				csd[0] = 0x40;
				csd[7] = c_size >> 16 & 0x3f;
				csd[8] = c_size >> 8;
				csd[9] = c_size;
			} else {
				// READ_BL_LEN 9, C_SIZE_MULT 7 (x512): C_SIZE = blocks / 512 - 1
				uint32_t c_size = blocks() / 512 - 1;
				csd[5] = 0x09;
				csd[6] = c_size >> 10 & 0x03;
				csd[7] = c_size >> 2;
				csd[8] = (c_size & 3) << 6;
				csd[9] = 0x03;          // C_SIZE_MULT's top two bits
				csd[10] = 0x80;         // and its lowest
			}
			for (uint8_t b : csd)
				put(b);
			put(0x12); put(0x34);
			break;
		}
		case 17: {
			uint32_t blk = sdhc ? arg : arg / 512;
			if (!sdhc && arg % 512) {
				printf("sd: read at byte %u\n", arg);
				errors++;
			}
			if (blk >= blocks()) {
				r1(0x40);       // parameter error
				errors++;
				printf("sd: read of block %u, past the end\n", blk);
				break;
			}
			r1(0x00);
			for (int i = 0; i < access; i++)
				put(0xff);                  // access time
			put(0xfe);
			for (int i = 0; i < 512; i++)
				put(image[(size_t)blk * 512 + i]);
			put(0xaa); put(0x55);
			rd_blocks++;
			break;
		}
		case 24: {
			uint32_t blk = sdhc ? arg : arg / 512;
			if (blk >= blocks()) {
				r1(0x40);
				errors++;
				printf("sd: write of block %u, past the end\n", blk);
				break;
			}
			r1(0x00);
			wr_state = 1;
			wr_addr = blk;
			wr_buf.clear();
			break;
		}
		default:
			printf("sd: CMD%d?\n", c);
			errors++;
			r1(0x04);       // illegal command
		}
	}
	void byte_in(uint8_t b)
	{
		if (wr_state == 1) {
			if (b == 0xfe)
				wr_state = 2;
			else if (b != 0xff) {
				printf("sd: %02x where a write's token should be\n", b);
				errors++;
				wr_state = 0;
			}
			return;
		}
		if (wr_state == 2) {
			wr_buf.push_back(b);
			if (wr_buf.size() == 514) {
				memcpy(&image[(size_t)wr_addr * 512], wr_buf.data(), 512);
				wr_blocks++;
				wr_state = 0;
				out.clear();
				out_pos = 0;
				put(0xe5);          // data accepted
				for (int i = 0; i < 6; i++)
					put(0x00);      // busy
			}
			return;
		}
		if (cmd_n == 0 && (b & 0xc0) != 0x40)
			return;                 // not a command's first byte
		cmd[cmd_n++] = b;
		if (cmd_n == 6) {
			cmd_n = 0;
			command();
		}
	}
	template <class D> void step(D *d)
	{
		int sck = d->sdc_clk;
		if (log && d->sdc_cs_n != cs_d)
			printf("sd: CS %s\n", d->sdc_cs_n ? "high" : "low");
		if (!d->sdc_cs_n && cs_d) {
			// Selected: the first byte's first bit is out before any clock
			out_byte = out_pos < out.size() ? out[out_pos++] : 0xff;
			out_bits = 7;
			d->sdc_miso = out_byte >> 7 & 1;
		}
		cs_d = d->sdc_cs_n;
		if (!present) {
			d->sdc_miso = 1;
			sck_d = sck;
			return;
		}
		if (d->sdc_cs_n) {
			if (sck && !sck_d)
				clocks_cs_high++;
			in_bits = 0;
			cmd_n = 0;
			d->sdc_miso = 1;
			sck_d = sck;
			return;
		}
		if (sck && !sck_d) {
			in_byte = in_byte << 1 | (d->sdc_mosi & 1);
			if (++in_bits == 8) {
				in_bits = 0;
				byte_in(in_byte);
			}
		}
		if (!sck && sck_d) {
			if (out_bits == 0) {
				out_byte = out_pos < out.size() ? out[out_pos++] : 0xff;
				out_bits = 8;
			}
			out_bits--;
			d->sdc_miso = out_byte >> out_bits & 1;
		}
		sck_d = sck;
	}
};


// ---------------------------------------------------------------------------
// The board's USB serial port (the BL616 bridge) as a pseudo-terminal: what
// a program writes to it goes to the PC's link at the
// rate the PC set, and what the PC sends comes out of it
struct Serial {
	int master = -1, slave = -1;
	std::deque<uint8_t> out;        // to the PC
	double tx_t = 0;                // clocks into the bit being sent
	int tx_bit = -1;                // -1 idle, 0 start, 1-8 data, 9 stop
	uint8_t tx_byte = 0;
	double rx_t = 0;
	int rx_bit = -1;
	uint8_t rx_byte = 0;
	int rx_d = 1;
	uint64_t to_pc = 0, from_pc = 0;

	static double bit(int rate)
	{
		static const double rates[] = {115200, 230400, 460800, 921600, 1500000, 2000000, 3000000};
		return CLK_HZ / rates[rate > 6 ? 6 : rate];
	}
	bool open_pty(const std::string &link)
	{
		master = posix_openpt(O_RDWR | O_NOCTTY);
		if (master < 0 || grantpt(master) || unlockpt(master))
			return false;
		const char *name = ptsname(master);
		// (the far side raw from the start: no echo of what the PC sends)
		slave = open(name, O_RDWR | O_NOCTTY);
		struct termios t;
		tcgetattr(slave, &t);
		cfmakeraw(&t);
		tcsetattr(slave, TCSANOW, &t);
		fcntl(master, F_SETFL, O_NONBLOCK);
		printf("serial port: %s\n", name);
		if (!link.empty()) {
			unlink(link.c_str());
			if (symlink(name, link.c_str()))
				perror(link.c_str());
		}
		return true;
	}
	template <class D> void step(D *d)
	{
		if (master < 0)
			return;
		double b = bit(d->link_rate);
		// From the program, now and then
		if ((now & 1023) == 0) {
			uint8_t buf[4096];
			ssize_t n = read(master, buf, sizeof buf);
			for (ssize_t i = 0; i < n; i++)
				out.push_back(buf[i]);
		}
		// To the PC's RX
		if (tx_bit < 0 && !out.empty()) {
			tx_byte = out.front();
			out.pop_front();
			tx_bit = 0;
			tx_t = 0;
			to_pc++;
		}
		if (tx_bit >= 0) {
			d->uart_rx = tx_bit == 0 ? 0 : tx_bit == 9 ? 1 : tx_byte >> (tx_bit - 1) & 1;
			if (++tx_t >= b) {
				tx_t -= b;
				if (++tx_bit == 10)
					tx_bit = -1;
			}
		} else
			d->uart_rx = 1;
		// From the PC's TX
		int l = d->uart_tx;
		if (rx_bit < 0) {
			if (rx_d && !l) {
				rx_bit = 0;
				rx_t = b / 2;
			}
		} else if (++rx_t >= b) {
			rx_t -= b;
			if (rx_bit == 0 && l)
				rx_bit = -1;
			else if (rx_bit >= 1 && rx_bit <= 8)
				rx_byte = rx_byte >> 1 | (l ? 0x80 : 0);
			if (rx_bit == 9) {
				if (write(master, &rx_byte, 1) != 1)
					;
				from_pc++;
				rx_bit = -1;
			} else if (rx_bit >= 0)
				rx_bit++;
		}
		rx_d = l;
	}
};
