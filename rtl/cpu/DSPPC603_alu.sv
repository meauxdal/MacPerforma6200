//============================================================================
//
//  DSPPC603 - PowerPC 603-class CPU core
//  Integer ALU (combinational)
//
//  Adder, compare, logic, count leading zeros, sign extension, and one
//  rotator with a mask generator that serves every rotate and shift.
//
//============================================================================

module DSPPC603_alu
(
	input  DSPPC603_pkg::int_ctl_t ctl,
	input  logic [31:0] a,
	input  logic [31:0] b,
	input  logic        ca_in,

	output logic [31:0] result,
	output logic [31:0] sum,         // the adder's sum on its own: the effective address of a memory access
	output logic        ca_out,
	output logic        ca_add, ca_imm,   // ... the adder's, and srawi's (the count SH whatever sh_reg says)
	output logic        ov_out,
	output logic        lt,          // compare results, A against B, signed or not as ctl says
	output logic        gt,
	output logic        eq,
	output logic        lt_s,        // ... and both at once, for the trap instructions
	output logic        lt_u,
	output logic        zero,        // the result is zero (found per operation, before the result's choice)
	output logic        neg,         // ... and its sign bit, likewise
	output logic        rot_zero,    // the rotator's result is zero, found without the rotator for the
	                                 // shifts (a under a mask of the count: the 66 MHz work, 2026-10-24)
	output logic [31:0] log_o,       // each operation's own result, for a flat choice outside (sum is the adder's)
	output logic [31:0] rot_o,
	output logic [31:0] rot_raw_o, rot_mask_o, rot_fill_o,   // rot_o's parts: raw & mask | fill
	input  logic [31:0] mask_imm,    // the immediate forms' mask and the mask rotated by the count, registered
	input  logic [31:0] mask_rot_imm, // with the operation by the pipeline (from the instruction's bits in ID)
	output logic        rot_imm_zero, // the rotator's result's zero and sign with the immediate count (SH),
	output logic        rot_imm_neg,  // whatever ctl.sh_reg says, the mask rotated by the count instead of
	                                 // the operand: CR0 of an immediate-count form from these, so that no
	                                 // forwarded operand goes through a rotator to CR0 (the 66 MHz work,
	                                 // 2026-10-24; a register-count record form takes a second cycle)
	output logic [31:0] clz_o,
	output logic [31:0] exts_o
);

import DSPPC603_pkg::*;

// ---- adder -----------------------------------------------------------------
logic [31:0] add_a;
logic        add_ci;
logic [32:0] add_sum;

always_comb begin
	add_a = ctl.inv_a ? ~a : a;
	case (ctl.cin)
		CIN_ONE: add_ci = 1'b1;
		CIN_CA:  add_ci = ca_in;
		default: add_ci = 1'b0;
	endcase
	add_sum = {1'b0, add_a} + {1'b0, b} + {32'd0, add_ci};
end

wire add_ov = (add_a[31] == b[31]) & (add_sum[31] != add_a[31]);

// ---- compare ---------------------------------------------------------------
// From the adder: a compare (and a trap) is decoded as b - a, so the carry
// out and the true sign of the sum say how A and B stand, signed and
// unsigned at once, without comparators of their own.
always_comb begin
	eq   = (a == b);
	lt_u = add_sum[32] & ~eq;                 // b - a has no borrow and is not zero
	lt_s = ~(add_sum[31] ^ add_ov) & ~eq;     // b - a is positive, overflow allowed for
	lt   = ctl.is_signed ? lt_s : lt_u;
	gt   = ~lt & ~eq;
end

// ---- logic -----------------------------------------------------------------
logic [3:0]  log_b;
logic [3:0]  log_raw;
logic [31:0] log_res;

// (as a truth table of the two bits, made from the control alone: one level
// of logic behind the operands)
logic [3:0] log_tt;      // indexed by {a, b}
always_comb begin
	for (int i = 0; i < 4; i++) begin
		log_b[i] = i[0] ^ ctl.log_inv_b;
		case (ctl.log_op)
			LOG_OR:  log_raw[i] = i[1] | log_b[i];
			LOG_XOR: log_raw[i] = i[1] ^ log_b[i];
			default: log_raw[i] = i[1] & log_b[i];
		endcase
		log_tt[i] = log_raw[i] ^ ctl.log_inv_out;
	end
	for (int i = 0; i < 32; i++) log_res[i] = log_tt[{a[i], b[i]}];
end

// ---- rotate and mask -------------------------------------------------------
// mask(mb, me): ones from bit mb through bit me in PowerPC numbering (bit 0 is
// the most significant), wrapping around when mb > me.
function automatic logic [31:0] mask_gen(input logic [4:0] mb, input logic [4:0] me);
	logic [31:0] m1;
	logic [31:0] m2;
	begin
		m1 = 32'hFFFFFFFF >> mb;
		m2 = 32'hFFFFFFFF << (5'd31 - me);
		mask_gen = (mb <= me) ? (m1 & m2) : (m1 | m2);
	end
endfunction

logic [5:0]  sh_n;       // shift count; bit 5 means "32 or more" for shifts
logic        rot_right;
logic [4:0]  rot_n;
// (an immediate count is ready early; a register's meets it in one level)
wire         rot_right_e = (ctl.rot_op == ROT_SRW) | (ctl.rot_op == ROT_SRAW);
wire  [4:0]  rot_n_i     = ctl.sh_reg ? 5'd0 : (ctl.sh ^ {5{rot_right_e}});
(* keep = "true" *) wire [4:0] rot_n_k = rot_n_i | ({5{ctl.sh_reg}} & (b[4:0] ^ {5{rot_right_e}}));
logic [31:0] rot_4, rot_16;
logic [31:0] rot;
logic [31:0] mask;
logic [31:0] rot_res, rot_fill;
logic        rot_ca;

always_comb begin
	sh_n = ctl.sh_reg ? b[5:0] : {1'b0, ctl.sh};

	// one rotator, left: right by n is left by ~n and once more. Three 4:1
	// steps, the extra place in the last (75 MHz: two rotators doubled the
	// operands' load)
	rot_right = (ctl.rot_op == ROT_SRW) | (ctl.rot_op == ROT_SRAW);
	rot_n     = rot_n_k;
	case (rot_n[1:0])
		2'd0: rot_4 = a;
		2'd1: rot_4 = {a[30:0], a[31]};
		2'd2: rot_4 = {a[29:0], a[31:30]};
		2'd3: rot_4 = {a[28:0], a[31:29]};
	endcase
	case (rot_n[3:2])
		2'd0: rot_16 = rot_4;
		2'd1: rot_16 = {rot_4[27:0], rot_4[31:28]};
		2'd2: rot_16 = {rot_4[23:0], rot_4[31:24]};
		2'd3: rot_16 = {rot_4[19:0], rot_4[31:20]};
	endcase
	case ({rot_n[4], rot_right})
		2'b00: rot = rot_16;
		2'b01: rot = {rot_16[30:0], rot_16[31]};
		2'b10: rot = {rot_16[15:0], rot_16[31:16]};
		2'b11: rot = {rot_16[14:0], rot_16[31:15]};
	endcase

	case (ctl.rot_op)
		// (a bit of a shift's mask is one function of the six count bits)
		ROT_SLW:           for (int i = 0; i < 32; i++) mask[i] = (sh_n <= 6'(i));
		ROT_SRW, ROT_SRAW: for (int i = 0; i < 32; i++) mask[i] = (sh_n <= 6'(31 - i));
		default:           mask = mask_gen(ctl.mb, ctl.me);
	endcase

	case (ctl.rot_op)
		ROT_RLWIMI: rot_fill = b & ~mask;
		ROT_SRAW:   rot_fill = {32{a[31]}} & ~mask;
		default:    rot_fill = 32'd0;
	endcase
	rot_res = (rot & mask) | rot_fill;

	// sraw, srawi: carry when a negative value loses any one bits: those are
	// a's low n bits (all of a for a count of 32 or more), found without the
	// rotator (the 66 MHz work, 2026-10-24: the rotator was in front of XER)
	rot_ca = a[31] & (sh_n[5] ? (|a) : (|(a & ~(32'hFFFFFFFF << sh_n[4:0]))));

	// a shift's result is zero when the bits of a it keeps are all zero: a
	// left shift keeps a's low 32-n bits, a right shift its high 32-n (and
	// an arithmetic one fills with the sign); a rotate's needs the rotator
	case (ctl.rot_op)
		ROT_SLW:  rot_zero = sh_n[5] | ~(|(a & (32'hFFFFFFFF >> sh_n[4:0])));
		ROT_SRW:  rot_zero = sh_n[5] | ~(|(a & (32'hFFFFFFFF << sh_n[4:0])));
		ROT_SRAW: rot_zero = ~a[31] & (sh_n[5] | ~(|(a & (32'hFFFFFFFF << sh_n[4:0]))));
		default:  rot_zero = ~(|rot_res);
	endcase
end

// The immediate-count forms' zero and sign without rotating the operand:
// rotl(a, n) & m == 0 exactly when a & rotr(m, n) == 0 (and rotr(a, n) & m
// when a & rotl(m, n)); the mask and its rotation come registered from the
// pipeline (made in ID from the instruction's own bits: a mask made here was
// as deep as the rotator it replaced, 2026-10-24). srawi's sign fill makes a
// negative operand's result non-zero; rlwimi adds the kept bits of b. The
// sign is one bit of the rotation (a 32:1 choice).
logic [63:0] a_rotl_i, a_rotr_i;
logic        rot_i31;
always_comb begin
	a_rotl_i = {a, a} << ctl.sh;
	a_rotr_i = {a, a} >> ctl.sh;
	case (ctl.rot_op)
		ROT_SRW, ROT_SRAW: rot_i31 = a_rotr_i[31];
		default:           rot_i31 = a_rotl_i[63];
	endcase
	case (ctl.rot_op)
		ROT_RLWIMI: begin
			rot_imm_zero = ~(|(a & mask_rot_imm)) & ~(|(b & ~mask_imm));
			rot_imm_neg  = mask_imm[31] ? rot_i31 : b[31];
		end
		ROT_SRAW: begin
			rot_imm_zero = ~a[31] & ~(|(a & mask_rot_imm));
			rot_imm_neg  = mask_imm[31] ? rot_i31 : a[31];
		end
		default: begin
			rot_imm_zero = ~(|(a & mask_rot_imm));
			rot_imm_neg  = mask_imm[31] & rot_i31;
		end
	endcase
end

// ---- count leading zeros ---------------------------------------------------
// (which nibble is the first that is not zero, and each nibble's own count
// beside it)
function automatic logic [5:0] clz32(input logic [31:0] v);
	logic [7:0]      nz, first;
	logic [7:0][1:0] low;
	begin
		clz32 = 6'd0;
		for (int k = 0; k < 8; k++) begin
			nz[k]  = |v[31 - 4*k -: 4];
			low[k] = v[31 - 4*k] ? 2'd0 : v[30 - 4*k] ? 2'd1 : v[29 - 4*k] ? 2'd2 : 2'd3;
		end
		for (int k = 0; k < 8; k++) begin
			first[k] = nz[k];
			for (int j = 0; j < k; j++) first[k] = first[k] & ~nz[j];
			clz32 = clz32 | ({6{first[k]}} & {1'b0, 3'(k), low[k]});
		end
		clz32[5] = ~(|nz);
	end
endfunction

// ---- result ----------------------------------------------------------------
assign sum = add_sum[31:0];
assign ca_add = add_sum[32];
assign ca_imm = a[31] & (|(a & ~(32'hFFFFFFFF << ctl.sh)));

assign log_o  = log_res;
assign rot_o  = rot_res;
assign rot_raw_o  = rot;
// (the mask of a shift by a register, from the register alone: the pipeline has
// the others' registered)
logic [31:0] rot_mask_b;
always_comb
	for (int i = 0; i < 32; i++)
		rot_mask_b[i] = rot_right ? (b[5:0] <= 6'(31 - i)) : (b[5:0] <= 6'(i));
assign rot_mask_o = rot_mask_b;
assign rot_fill_o = rot_fill;
assign clz_o  = {26'd0, clz32(a)};
assign exts_o = ctl.ext_byte ? {{24{a[7]}}, a[7:0]} : {{16{a[15]}}, a[15:0]};

always_comb begin
	ca_out = add_sum[32];
	ov_out = add_ov;
	case (ctl.alu_op)
		ALU_LOGIC: begin result = log_res; zero = ~(|log_res); neg = log_res[31]; end
		ALU_ROT:   begin result = rot_res; ca_out = rot_ca; zero = ~(|rot_res); neg = rot_res[31]; end
		ALU_CNTLZ: begin result = {26'd0, clz32(a)}; zero = a[31]; neg = 1'b0; end
		ALU_EXTS:  begin
			result = ctl.ext_byte ? {{24{a[7]}}, a[7:0]} : {{16{a[15]}}, a[15:0]};
			zero   = ctl.ext_byte ? ~(|a[7:0]) : ~(|a[15:0]);
			neg    = ctl.ext_byte ? a[7] : a[15];
		end
		default:   begin result = add_sum[31:0]; zero = ~(|add_sum[31:0]); neg = add_sum[31]; end
	endcase
end

endmodule
