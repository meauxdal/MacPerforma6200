//============================================================================
//
//  DSPPC603 - PowerPC 603-class CPU core
//  Floating-point unit
//
//  Holds no architectural state: operand values and FPSCR in, result and the
//  new FPSCR out. verilator/fpmodel.py is the executable specification this
//  module follows (its 603 mode); both are checked against results from a
//  real 603e. The one difference from DSPPC604_fpu: frC of a single-precision
//  multiply is rounded to 25 bits first (see the multiply).
//
//  Handshake (same as the integer unit)
//    The requester holds req_valid, ctl, the operands, their classes
//    (cls_a/b/c, fp_classify of each operand, found by the requester beside
//    the operand so that no conversion of it sits in front of the class)
//    and fpscr_in steady until the response is taken. resp_valid stays high,
//    with the results, until a cycle in which resp_ready is high too.
//
//    fmr fneg fabs fnabs fsel                the cycle after the request,
//                                           which stays until then
//    fcmpu fcmpo                            operand + response registers
//    everything else                        several cycles, see the stages
//
//    result_we is low when an enabled invalid-operation or zero-divide
//    exception keeps the target register unchanged. fex is the new
//    FPSCR[FEX]; the requester decides with MSR[FE0,FE1] whether to trap.
//
//  One datapath serves every arithmetic instruction:
//
//    x * y + z   fadd (y = 1), fmul (z absent: the product goes straight to
//                the back end, a cycle fewer), fmadd..., frsp and fctiw
//                (product absent, z = operand)
//    x / z       fdiv, fres (x = 1); two quotient bits per cycle, which
//                makes fdiv 33 cycles and fdivs 19 (a 603: 33 and 18)
//
//  followed by a shared normalise - shift - round - pack back end.
//
//  Non-IEEE mode (FPSCR[NI]) does what a 604 does: a result that would be
//  denormalised is delivered as a signed zero and reported as an inexact
//  underflow; denormal operands are computed with as in IEEE mode.
//
//  OPERAND_REG = 1 takes the operands, control and FPSCR into registers in
//  the request cycle and works from those a cycle later, so the requester's
//  forwarding network ends at a register; arithmetic, moves and selects then
//  take one cycle more. Compares always use the operand registers and then
//  register their condition/FPSCR response, independently of OPERAND_REG.
//
//  The results that need no arithmetic (NaN operands, infinities, zeros, the
//  invalid operations) are found in the cycle after the request, from the
//  operand registers, while the first stage has already begun: only an
//  operation with such operands takes a cycle more. Before 2026-10-10 they
//  were found in the request cycle, and that select, behind the requester's
//  forwarding, was the slowest path of the whole CPU.
//
//============================================================================

module DSPPC603_fpu
#(
	parameter int OPERAND_REG = 0            // (no longer used: operands always reach the first stage directly)
)
(
	input  logic        clk,
	input  logic        reset,
	input  logic        flush,
	input  logic        no_early,     // (unused: every answer comes from registers)

	input  logic        req_valid,
	output logic        req_ready,
	input  logic        req_own,     // the requester waits for this request's answer; the others' it always takes at once
	output logic        pipe_ok,     // req_ready for a request that is no move, compare or req_own's, from registers
	output logic        req_simple,  // the request presented is answered in its own cycle, from no state: keep presenting it until the answer is taken
	input  DSPPC603_pkg::fpu_ctl_t ctl,
	input  logic [63:0] a,           // frA
	input  logic [63:0] b,           // frB
	input  logic [63:0] c,           // frC
	input  DSPPC603_pkg::fp_cls_t cls_a,   // the operands' classes (fp_classify of each)
	input  DSPPC603_pkg::fp_cls_t cls_b,
	input  DSPPC603_pkg::fp_cls_t cls_c,
	input  logic [31:0] fpscr_in,

	output logic        resp_valid,
	output logic        resp_own,     // resp_valid, and the answer is the one the requester waits for (req_own)
	output logic        resp_back,    // answer from the back end, excluding simple operations
	output logic        resp_queued,  // answer for the completion queue, registered with fin_v
	input  logic        resp_ready,
	output logic [63:0] result,
	output logic        result_we,
	output logic [31:0] fpscr_out,
	output logic [3:0]  cr_out,      // CR1 for Rc forms, the compare result for fcmp
	output logic        fex,
	// the result's FPSCR effects on their own (what fpscr_out applied to
	// fpscr_in), for a requester that commits the operation later, in order,
	// against the FPSCR of that time: the bits set, FR and FI, the class
	output logic [31:0] set_out,
	output logic        fr_out,
	output logic        fi_out,
	output logic        fprf_we_out,
	output logic [4:0]  fprf_out,
	output logic        cmp_out      // the answer is a compare's: fprf_out[3:0] is its condition (FPSCR's C bit stays)
);

import DSPPC603_pkg::*;

// FPSCR bit numbers (bit 31 is FX, the architecture's bit 0)
localparam int B_OX = 28, B_UX = 27, B_ZX = 26, B_XX = 25;
localparam int B_VXSNAN = 24, B_VXISI = 23, B_VXIDI = 22, B_VXZDZ = 21;
localparam int B_VXIMZ = 20, B_VXVC = 19, B_VXSQRT = 9, B_VXCVI = 8;
localparam int B_VE = 7, B_OE = 6, B_UE = 5, B_ZE = 4;

localparam logic [31:0] VX_ALL = 32'h01F80700;   // every invalid-operation cause
localparam logic [31:0] STICKY = 32'h1FF80700;   // every exception bit that sets FX

localparam logic [63:0] QNAN = 64'h7FF8000000000000;

// ---- FPSCR helpers ---------------------------------------------------------
// (fpscr_update is the package's: the pipeline applies a queued
// operation's effects with it too)

// result class, as FPSCR[FPRF]. A single-precision denormal is held as a
// normalised double, so the rounding stage says whether the result was
// denormalised (den_in); one that an enabled underflow scaled into range is a
// normal number whatever its exponent, as a 604 reports it.
function automatic logic [4:0] fprf_of(input logic [63:0] x, input logic den_in);
	logic s, emax, ezero, fzero, den;
	begin
		s     = x[63];
		emax  = (x[62:52] == 11'h7FF);
		ezero = (x[62:52] == 11'd0);
		fzero = (x[51:0] == 52'd0);
		den   = ezero | den_in;
		if (emax & ~fzero)      fprf_of = 5'b10001;
		else if (emax)          fprf_of = s ? 5'b01001 : 5'b00101;
		else if (ezero & fzero) fprf_of = s ? 5'b10010 : 5'b00010;
		else if (den)           fprf_of = s ? 5'b11000 : 5'b10100;
		else                    fprf_of = s ? 5'b01000 : 5'b00100;
	end
endfunction

// ---- the request as the unit sees it ----------------------------------------
// With OPERAND_REG everything below works from these registers, filled in
// the request cycle; without it, from the ports.
logic [63:0] a_q, b_q, c_q;
fp_cls_t     ka_q, kb_q, kc_q;
fpu_ctl_t    ctl_q;
logic [31:0] fpscr_i_q;
wire [63:0]  ia     = (OPERAND_REG != 0) ? a_q : a;
wire [63:0]  ib     = (OPERAND_REG != 0) ? b_q : b;
wire [63:0]  ic     = (OPERAND_REG != 0) ? c_q : c;
wire [31:0]  ifpscr = (OPERAND_REG != 0) ? fpscr_i_q : fpscr_in;
fpu_ctl_t    ictl;
assign ictl = (OPERAND_REG != 0) ? ctl_q : ctl;

// ---- operand classes -------------------------------------------------------
// of the operands as presented (the requester's fp_classify): the moves,
// select and compare, and the datapath's set-up in the request cycle
fp_cls_t ka, kb, kc;
assign ka = (OPERAND_REG != 0) ? ka_q : cls_a;
assign kb = (OPERAND_REG != 0) ? kb_q : cls_b;
assign kc = (OPERAND_REG != 0) ? kc_q : cls_c;

wire        a_s = ka.s, b_s = kb.s, c_s = kc.s;
wire        a_ez = ka.ez, b_ez = kb.ez, c_ez = kc.ez;
wire        a_zero = ka.zero, b_zero = kb.zero, c_zero = kc.zero;
wire        a_den = ka.den, b_den = kb.den, c_den = kc.den;
wire        a_nan = ka.nan, b_nan = kb.nan;
wire        a_snan = ka.snan, b_snan = kb.snan;

// magnitude m * 2**e for a finite operand; a denormal has exponent field 1
wire [52:0] a_m = {~a_ez, ia[51:0]};
wire [52:0] b_m = {~b_ez, ib[51:0]};
wire [52:0] c_m = {~c_ez, ic[51:0]};
// Only the low bit changes when a zero exponent is treated as one.
wire signed [13:0] a_x = $signed({3'b000, ia[62:53], ia[52] | a_ez});     // biased
wire signed [13:0] b_x = $signed({3'b000, ib[62:53], ib[52] | b_ez});
wire signed [13:0] a_e = a_x - 14'sd1075;
wire signed [13:0] b_e = b_x - 14'sd1075;
wire signed [13:0] c_e = $signed({3'b000, c_ez ? 11'd1 : ic[62:52]}) - 14'sd1075;

// ---- what the instruction is ----------------------------------------------
typedef struct packed {
	logic simple;   // answered in the request cycle
	logic div;      // fdiv, fres
	logic rsq;
	logic isint;    // fctiw, fctiwz
	logic sub;      // the frB operand is subtracted
	logic neg;      // the result is negated
	logic use_a, use_b, use_c;
	logic sgl;      // rounded to single precision: opcode 59, and frsp
} opdec_t;

function automatic opdec_t decode_op(input fpu_ctl_t fc);
	begin
		decode_op = '0;
		case (fc.op)
			FPU_ADD:    begin decode_op.use_a = 1; decode_op.use_b = 1; end
			FPU_SUB:    begin decode_op.use_a = 1; decode_op.use_b = 1; decode_op.sub = 1; end
			FPU_MUL:    begin decode_op.use_a = 1; decode_op.use_c = 1; end
			FPU_DIV:    begin decode_op.use_a = 1; decode_op.use_b = 1; decode_op.div = 1; end
			FPU_MADD:   begin decode_op.use_a = 1; decode_op.use_b = 1; decode_op.use_c = 1; end
			FPU_MSUB:   begin decode_op.use_a = 1; decode_op.use_b = 1; decode_op.use_c = 1; decode_op.sub = 1; end
			FPU_NMADD:  begin decode_op.use_a = 1; decode_op.use_b = 1; decode_op.use_c = 1; decode_op.neg = 1; end
			FPU_NMSUB:  begin decode_op.use_a = 1; decode_op.use_b = 1; decode_op.use_c = 1; decode_op.sub = 1; decode_op.neg = 1; end
			FPU_RSP:    begin decode_op.use_b = 1; end
			FPU_CTIW,
			FPU_CTIWZ:  begin decode_op.use_b = 1; decode_op.isint = 1; end
			FPU_RES:    begin decode_op.use_b = 1; decode_op.div = 1; end
			FPU_RSQRTE: begin decode_op.use_b = 1; decode_op.rsq = 1; end
			default:    decode_op.simple = 1;   // moves, fsel, compares
		endcase
		decode_op.sgl = fc.single | (fc.op == FPU_RSP);
	end
endfunction

opdec_t od;
assign od = decode_op(ictl);

wire op_simple = od.simple;
wire op_div    = od.div;
wire op_rsq    = od.rsq;
wire op_int    = od.isint;
wire op_sub    = od.sub;
wire op_neg    = od.neg;
wire use_a     = od.use_a, use_b = od.use_b, use_c = od.use_c;
wire op_sgl    = od.sgl;

// ---- moves and select: combinational; compare: registered operands ----------
logic [63:0] simple_result;
logic [31:0] simple_fpscr;
logic [3:0]  simple_cr;

// Compare always uses the captured request. This separates forwarded LFS
// normalization from the magnitude comparison, including OPERAND_REG=0.
wire cmp_un = ka_q.nan | kb_q.nan;
wire cmp_bz = ka_q.zero & kb_q.zero;
wire cmp_lt = ~cmp_un & ~cmp_bz & ((ka_q.s & ~kb_q.s) |
              (~ka_q.s & ~kb_q.s & (a_q[62:0] < b_q[62:0])) |
              (ka_q.s & kb_q.s & (a_q[62:0] > b_q[62:0])));
wire cmp_eq = ~cmp_un & (cmp_bz | (a_q == b_q));
wire cmp_gt = ~cmp_un & ~cmp_lt & ~cmp_eq;
wire [3:0] cmp_cc = {cmp_lt, cmp_gt, cmp_eq, cmp_un};
logic [31:0] cmp_fpscr, cmp_set;

always_comb begin : compare_fpscr
	logic cmp_snan;
	cmp_set = 32'd0;
	cmp_snan = ka_q.snan | kb_q.snan;
	cmp_set[B_VXSNAN] = cmp_snan;
	if (ctl_q.op == FPU_CMPO)
		cmp_set[B_VXVC] = cmp_snan ? ~fpscr_i_q[B_VE] : cmp_un;
	cmp_fpscr = fpscr_update(fpscr_i_q, cmp_set, 1'b0, 1'b0, 1'b0,
	                         1'b1, {fpscr_i_q[16], cmp_cc});
end

// (a move's or select's result is registered, so that the requester's
// forwarding and the select's test of frA do not meet the result's way out in
// one cycle: 75 MHz)
logic        simple_rdy;     // simple_result is the request's
logic [63:0] simple_now;
always_comb begin : simple_ops
	simple_now    = ib;
	simple_fpscr  = ifpscr;
	simple_cr     = ifpscr[31:28];

	case (ictl.op)
		FPU_NEG:  simple_now = {~ib[63], ib[62:0]};
		FPU_ABS:  simple_now = {1'b0, ib[62:0]};
		FPU_NABS: simple_now = {1'b1, ib[62:0]};
		default: ;                       // (fsel: frB, or frC below)
	endcase
end
logic [63:0] simple_b;
assign simple_result = ((ctl_q.op == FPU_SEL) & ~ka_q.nan & (ka_q.zero | ~ka_q.s)) ? c_q : simple_b;
always_ff @(posedge clk) begin
	simple_b      <= simple_now;
	simple_rdy    <= take & req_simple & ~(resp_valid & resp_ready) & ~reset;   // (flushed, its request is gone)
end
/* synthesis translate_off */
always_ff @(posedge clk)
	if (~reset & req_valid & req_simple & simple_rdy &
	    (simple_result != (((ictl.op == FPU_SEL) & ~a_nan & (a_zero | ~a_s)) ? ic : simple_now)))
		$fatal(1, "a move's operands changed while it was presented");
/* synthesis translate_on */

// ---- results that need no arithmetic ---------------------------------------
// NaN operands, infinities, zeros and the invalid operations: found in the
// cycle after the request (sp_check), from the operand registers.
logic        sp_valid;
logic [63:0] sp_result;
logic [31:0] sp_set;        // exception bits
logic        sp_fprf_we;

fp_cls_t qa, qb, qc;
opdec_t  qd;
assign qa = ka_q;
assign qb = kb_q;
assign qc = kc_q;
assign qd = decode_op(ctl_q);

wire        q_sb_eff  = qb.s ^ qd.sub;         // sign frB contributes with
wire        q_s_prod  = qa.s ^ qc.s;
wire        q_rn_down = (fpscr_i_q[1:0] == 2'b11);
wire        q_imz     = (qa.inf & qc.zero) | (qa.zero & qc.inf);
wire        q_nan_any  = (qd.use_a & qa.nan)  | (qd.use_b & qb.nan)  | (qd.use_c & qc.nan);
wire        q_snan_any = (qd.use_a & qa.snan) | (qd.use_b & qb.snan) | (qd.use_c & qc.snan);

// the NaN operand that propagates: frA first, then frB, then frC; made
// quiet, and for single precision without the bits a single cannot hold
wire [63:0] nan_pick = (qd.use_a & qa.nan) ? a_q : (qd.use_b & qb.nan) ? b_q : c_q;
wire [63:0] nan_res  = {nan_pick[63:52], 1'b1, nan_pick[50:29], qd.sgl ? 29'd0 : nan_pick[28:0]};

always_comb begin : special_results
	logic is_nan;   // the special result is a NaN (never negated)

	sp_valid   = 1'b0;
	sp_result  = 64'd0;
	sp_set     = 32'd0;
	sp_fprf_we = 1'b1;
	is_nan     = 1'b0;

	case (ctl_q.op)
	FPU_ADD, FPU_SUB: begin
		if (q_nan_any) begin
			sp_valid = 1; sp_result = nan_res; is_nan = 1;
		end
		else if (qa.inf & qb.inf) begin
			sp_valid = 1;
			if (qa.s != q_sb_eff) begin sp_set[B_VXISI] = 1; sp_result = QNAN; is_nan = 1; end
			else sp_result = {qa.s, 11'h7FF, 52'd0};
		end
		else if (qa.inf) begin sp_valid = 1; sp_result = {qa.s, 11'h7FF, 52'd0}; end
		else if (qb.inf) begin sp_valid = 1; sp_result = {q_sb_eff, 11'h7FF, 52'd0}; end
		else if (qa.zero & qb.zero) begin
			sp_valid = 1; sp_result = {(qa.s == q_sb_eff) ? qa.s : q_rn_down, 63'd0};
		end
	end

	FPU_MUL: begin
		if (q_nan_any) begin
			sp_valid = 1; sp_result = nan_res; is_nan = 1;
		end
		else if (q_imz) begin
			sp_valid = 1; sp_set[B_VXIMZ] = 1; sp_result = QNAN; is_nan = 1;
		end
		else if (qa.inf | qc.inf) begin sp_valid = 1; sp_result = {q_s_prod, 11'h7FF, 52'd0}; end
		else if (qa.zero | qc.zero) begin sp_valid = 1; sp_result = {q_s_prod, 63'd0}; end
	end

	FPU_MADD, FPU_MSUB, FPU_NMADD, FPU_NMSUB: begin
		// infinity times zero is flagged even beside a NaN operand
		if (q_imz) sp_set[B_VXIMZ] = 1;
		if (q_nan_any) begin
			sp_valid = 1; sp_result = nan_res; is_nan = 1;
		end
		else if (q_imz) begin
			sp_valid = 1; sp_result = QNAN; is_nan = 1;
		end
		else if (qa.inf | qc.inf) begin
			sp_valid = 1;
			if (qb.inf & (q_sb_eff != q_s_prod)) begin sp_set[B_VXISI] = 1; sp_result = QNAN; is_nan = 1; end
			else sp_result = {q_s_prod, 11'h7FF, 52'd0};
		end
		else if (qb.inf) begin sp_valid = 1; sp_result = {q_sb_eff, 11'h7FF, 52'd0}; end
		else if ((qa.zero | qc.zero) & qb.zero) begin
			sp_valid = 1; sp_result = {(q_s_prod == q_sb_eff) ? q_s_prod : q_rn_down, 63'd0};
		end
	end

	FPU_DIV: begin
		if (q_nan_any) begin
			sp_valid = 1; sp_result = nan_res; is_nan = 1;
		end
		else if (qa.inf & qb.inf) begin
			sp_valid = 1; sp_set[B_VXIDI] = 1; sp_result = QNAN; is_nan = 1;
		end
		else if (qa.zero & qb.zero) begin
			sp_valid = 1; sp_set[B_VXZDZ] = 1; sp_result = QNAN; is_nan = 1;
		end
		else if (qa.inf) begin sp_valid = 1; sp_result = {qa.s ^ qb.s, 11'h7FF, 52'd0}; end
		else if (qb.inf) begin sp_valid = 1; sp_result = {qa.s ^ qb.s, 63'd0}; end
		else if (qb.zero) begin
			sp_valid = 1; sp_set[B_ZX] = 1; sp_result = {qa.s ^ qb.s, 11'h7FF, 52'd0};
		end
		else if (qa.zero) begin sp_valid = 1; sp_result = {qa.s ^ qb.s, 63'd0}; end
	end

	FPU_RES: begin
		if (q_nan_any) begin
			sp_valid = 1; sp_result = nan_res; is_nan = 1;
		end
		else if (qb.inf) begin sp_valid = 1; sp_result = {qb.s, 63'd0}; end
		else if (qb.zero) begin
			sp_valid = 1; sp_set[B_ZX] = 1; sp_result = {qb.s, 11'h7FF, 52'd0};
		end
	end

	FPU_RSP: begin
		if (q_nan_any) begin
			sp_valid = 1; sp_result = nan_res; is_nan = 1;
		end
		else if (qb.inf | qb.zero) begin sp_valid = 1; sp_result = b_q; end
	end

	FPU_CTIW, FPU_CTIWZ: begin
		// The upper word of the result is undefined; the 604 writes FFF80000,
		// with the lowest bit set when a negative operand converts to zero.
		sp_fprf_we = 1'b0;
		if (q_nan_any) begin
			sp_valid = 1; sp_set[B_VXCVI] = 1; sp_result = 64'hFFF8000080000000;
		end
		else if (qb.inf) begin
			sp_valid = 1; sp_set[B_VXCVI] = 1;
			sp_result = qb.s ? 64'hFFF8000080000000 : 64'hFFF800007FFFFFFF;
		end
		else if (qb.zero) begin
			sp_valid = 1; sp_result = {31'h7FFC0000, qb.s, 32'd0};
		end
	end

	FPU_RSQRTE: begin
		if (q_nan_any) begin
			sp_valid = 1; sp_result = nan_res; is_nan = 1;
		end
		else if (qb.zero) begin
			sp_valid = 1; sp_set[B_ZX] = 1; sp_result = {qb.s, 11'h7FF, 52'd0};
		end
		else if (qb.s) begin
			sp_valid = 1; sp_set[B_VXSQRT] = 1; sp_result = QNAN; is_nan = 1;
		end
		else if (qb.inf) begin sp_valid = 1; sp_result = 64'd0; end
	end

	default: ;
	endcase

	if (q_snan_any) sp_set[B_VXSNAN] = 1'b1;
	if (qd.neg & sp_valid & ~is_nan) sp_result[63] = ~sp_result[63];
end

// ---- state -----------------------------------------------------------------
// The front holds one operation: the request's first stage (the multiplier's
// partial products, or fadd's alignment), or what is no pipeline: denormal
// operands, the divider, the estimate, a compare.
typedef enum logic [3:0] {
	F_IDLE,
	F_OPND,     // a compare, from the operand registers
	F_PREA,     // normalise denormal operands, two cycles each
	F_PREB,
	F_PREC,
	F_MUL1,     // partial products; alignment distance
	F_ALGN,     // fadd, fsub: no product to form; alignment distance and aligned addend at once
	F_DIV0,     // divide set-up
	F_DIV,      // two quotient bits per cycle
	F_RSQ,      // reciprocal square root estimate
	F_SPEC      // a special result found in one of the other states joins the pipeline
} fstate_t;
fstate_t fstate;

// Behind it a pipeline, an operation a cycle: M (the product; the aligned
// addend), A (the sum's magnitude), N (normalise; where to round), R (round,
// range checks, pack) and the answer's registers, fin_*. fadd skips M when it
// is empty, and fmul skips A. It all moves together, or holds: while N counts
// the leading zeros of a sum that may have cancelled (lzc_q, two cycles),
// while R shifts an integer or a denormal to its rounding point (shf_q), and
// while the requester's own answer waits for it. All of that is from
// registers, so the requester's readiness enables nothing here (75 MHz).
typedef struct packed {
	logic       own;           // the requester waits for the answer itself (the rest are taken as they come)
	logic       sp;            // a special result: it is in sp_fifo
	logic       sgl;           // round to single precision
	logic       int_;          // convert to integer
	logic       neg;
	logic [1:0] rn;            // rounding mode in effect
	logic [7:0] en;            // FPSCR's low byte: the enables, NI, RN
} fctl_t;
fctl_t f_c, m_c, a_c, n_c, r_c;   // the front's, and each stage's
logic  v_m, v_a, v_n, v_r, fin_v;
logic [1:0] lzc_q;
logic  shf_q;
logic  fin_own;
logic  flush_q;            // the flush, a cycle late
logic  own_in;             // the operation in the unit is the requester's own: only that is flushed
// (the requester's own answer may wait for it, but then nothing is behind it:
// the requester asks for nothing more meanwhile)
logic  hold_q;             // lzc_q or shf_q, in one register (75 MHz: it enables the whole unit)
wire   hold  = hold_q;
/* synthesis translate_off */
always_ff @(posedge clk) begin
	if (~reset & (hold_q != ((|lzc_q) | shf_q)))
		$fatal(1, "the pipeline's hold differs from its reasons");
	if (~reset & fin_v & fin_own & (v_m | v_a | v_n | v_r | (fstate != F_IDLE)))
		$fatal(1, "an FP operation is behind the requester's own");
end
/* synthesis translate_on */
wire   empty = ~(v_m | v_a | v_n | v_r | fin_v);
logic  f_div, f_rsq;

// x * y + z, or x / z
logic [52:0] mx, my, mz;
logic signed [13:0] ex, ey, ez;
logic signed [13:0] a_dist, a_over, a_lost;    // fadd's alignment, as loaded: ex - ez + 56, - 108, - 52
logic        s_p_f, s_z_f; // sign of the product or quotient; sign the addend contributes with
logic        p_zero;       // no product
logic        z_zero;       // no addend
logic [52:0] m_mz;         // M's addend, signs and flags
logic        m_sp, m_sz, m_alone;   // (m_alone: a product and no addend)
logic        s_p, s_z;     // A's signs

// the special results on their way down the pipeline: found in the cycle
// after the request, kept in spx for one more, then in a small FIFO that R's
// operation takes its own from
typedef struct packed {
	logic [63:0] result;
	logic [31:0] set;
	logic        fprf_we;
} spec_t;
spec_t      spx, sp_out;
logic       spx_v;
spec_t      sp_fifo [4];
logic [1:0] sp_w, sp_r;
assign sp_out = sp_fifo[sp_r];

// the answer
logic [7:0]  fin_en;       // the enables its operation saw
logic [63:0] fin_result;
logic [31:0] fin_set;
logic        fin_fr;
logic        fin_fi;
logic        fin_fprf_we;
logic        fin_den;      // the result was denormalised in its own format
logic        fin_compare;
logic [31:0] fin_cmp_fpscr, fin_cmp_set;
logic [3:0]  fin_cmp_cr;

// ---- operand normaliser (denormal inputs only) -----------------------------
logic [52:0] pre_in;
logic [5:0]  pre_lz;

always_comb begin
	case (fstate)
		F_PREA:  pre_in = mx;
		F_PREB:  pre_in = mz;
		default: pre_in = my;
	endcase
end

DSPPC603_lzc #(.WIDTH(53)) pre_lzc
(
	.in    (pre_in),
	.count (pre_lz)
);

// count in one cycle, shift in the next: denormals are rare and this path
// would otherwise set the clock
logic        pre_phase;
logic [5:0]  pre_lz_q;

wire [52:0]        pre_out = pre_in << pre_lz_q;
wire signed [13:0] pre_adj = $signed({8'd0, pre_lz_q});

// ---- multiply --------------------------------------------------------------
// 53 x 53 as four products of at most 27 x 27, one DSP block each.
//
// The 603's single-precision multiplier operand. For an operation rounded to
// single precision (fmuls, fmadds, fmsubs, fnmadds, fnmsubs), a 603e uses
// frC's significand rounded to 25 bits, a half rounded up: its top 25 bits
// plus the 26th (as a radix-4 Booth recoding of the top 26 bits would). The
// product with frA, the addend frB and the rounding to single are then exact
// as for any other operation. Measured on the Performa 6300's 603e: all 630
// single-precision rows where the 604 differs (frC not representable in
// single precision) and none of the 14,010 others (docs/DSPPC603_notes.md).
// Here: frC's high field (bits 52-27) is kept as it is, its low field
// (bits 26-0) replaced by bit 27 alone, so that the two products with the
// low field become frA shifted (or nothing) and c counts as
// (c[52:28] + c[27]) * 2**28. The product is then at most frA * 2**53: it
// still fits bits 105..0 with its leading one at 105 or 104. (frB alone,
// fadd's 1.0, frsp's absent product: bit 27 and the low field are zero.)
wire c_round = f_c.sgl;
logic [53:0]  pp_ll;
logic [52:0]  pp_lh;
logic [52:0]  pp_hl;
logic [51:0]  pp_hh;
logic [105:0] p_q;

wire [53:0]  pp_mid = {1'b0, pp_lh} + {1'b0, pp_hl};
wire [105:0] p_sum  = {pp_hh, 54'd0} + {25'd0, pp_mid, 27'd0} + {52'd0, pp_ll};

// ---- align the addend ------------------------------------------------------
// The sum is formed in a 162-bit window. The product sits in bits 105..0. The
// addend starts with its last place at bit 108 and moves right by the
// distance between the exponents; what leaves the bottom becomes sticky. If
// the addend is larger than that, it stays at the top and the window follows
// it: the product is then entirely below the rounding point.
logic signed [13:0] e_win_f;    // the two below, as the front makes them
logic [7:0]         sr_f;
logic signed [13:0] e_win;      // weight of window bit 0 (A's; N's is e_win_n)
logic signed [13:0] e_win_n;
logic [7:0]         sr;
logic [160:0]       zal;
logic               zst;

wire signed [13:0] e_prod = ex + ey;
wire signed [13:0] e_dist = e_prod - ez + 14'sd108;
wire               pin_z  = p_zero | (~z_zero & e_dist[13]);
function automatic logic [161:0] align_z(input logic [52:0] m, input logic [7:0] amount);
	logic [160:0] v;
	logic         s;
	begin
		v = {m, 108'd0};
		s = 1'b0;
		for (int i = 0; i < 8; i++) begin
			if (amount[i]) begin
				s = s | (|(v & ((161'd1 << (1 << i)) - 161'd1)));
				v = v >> (1 << i);
			end
		end
		align_z = {v, s};
	end
endfunction

// ---- add -------------------------------------------------------------------
logic [161:0] r_q;         // magnitude of the sum, or the quotient
logic         r_sign;
logic         r_sticky;

wire [162:0] add_p   = {57'd0, p_q};
wire [162:0] add_z   = {2'd0, zal};
wire [162:0] add_sum = add_p + add_z;
wire [162:0] add_pz  = add_p - add_z - {162'd0, zst};   // negative: addend is larger
wire [162:0] add_zp  = add_z - add_p;
wire         eff_sub = s_p ^ s_z;

// the magnitude of the sum, and its sign
logic [161:0] r_next;
logic         r_next_sign;

always_comb begin
	if (~eff_sub)        begin r_next = add_sum[161:0]; r_next_sign = s_p; end
	else if (add_pz[162]) begin r_next = add_zp[161:0];  r_next_sign = s_z; end
	else                 begin r_next = add_pz[161:0];  r_next_sign = s_p; end
end

// Where the sum's leading one is, without counting: the addend's leading one
// is at bit 160 - sr and the product's at 105 or 104. When one is at least
// two places above the other the sum's top is within one place of it (no
// cancellation past that). For the addend pinned at the top (sr = 0: frsp,
// fctiw, an addend far larger than the product) and for a product at least
// four times the addend (sr >= 58) the place is fixed, so five bits there
// give the leading-zero count and S_LZC is skipped. The rest (an addend
// larger than the product by up to 2**55: a window at a variable place,
// which did not fit the cycle after the adder) count the whole sum in S_LZC
// as before; so does a window with no one in it (not expected: a guard).
wire        add_pin  = (sr == 8'd0);
wire        add_fast = add_pin | (sr >= 8'd58);
wire [4:0]  add_win  = add_pin ? r_next[161:157] : r_next[107:103];
wire [7:0]  add_lz   = (add_pin ? 8'd0 : 8'd54) + (add_win[4] ? 8'd0 : add_win[3] ? 8'd1 :
                                                   add_win[2] ? 8'd2 : add_win[1] ? 8'd3 : 8'd4);
// An effective addition's larger term has its top at 160 - sr (the addend)
// or at 105 or 104 (the product); the sum's leading one is there or one
// place above. The count for the place above, from registers alone:
wire [7:0]  add_plz    = p_q[105] ? 8'd55 : 8'd56;
// S_ALGN's distance: fadd's y is 1.0 (ey = -52), so e_dist is ex - ez + 56.
// It is found as the operands are loaded (75 MHz: the subtraction was in front
// of the shifter). Whether the addend is pinned at the top (a negative
// distance) or wholly shifted out (beyond 163: a_over, the distance less 164,
// is not negative) is decided beside the shift and only selects at the end.
wire        a_pin      = p_zero | (~z_zero & a_dist[13]);
wire        a_big      = ~a_over[13];
/* synthesis translate_off */
always_ff @(posedge clk)
	if (~reset & (fstate == F_ALGN) & ((a_dist != ex - ez + 14'sd56) | (~a_pin & (a_big != (a_dist > 14'sd163)))))
		$fatal(1, "fadd's alignment distance differs");
/* synthesis translate_on */
wire [7:0]  algn_sr    = a_pin ? 8'd0 : a_big ? 8'd163 : a_dist[7:0];
// S_ALGN's sticky bit without OR-ing through the shifter: the addend's bit i
// sits at 108 + i and is shifted out when that is below the distance: its
// lowest distance - 108 bits (a_lost) are lost, tested under a mask beside the
// shift.
logic [15:0] lost_fine;
logic        lost_any;
always_comb begin
	lost_fine = ~(16'hFFFF << a_lost[3:0]);
	lost_any  = (a_lost[12:6] != 7'd0) & (|mz);
	for (int g = 0; g < 4; g++) begin
		if (a_lost[5:4] > 2'(g))       lost_any = lost_any | (|(16'(mz >> (16 * g))));
		else if (a_lost[5:4] == 2'(g)) lost_any = lost_any | (|(16'(mz >> (16 * g)) & lost_fine));
	end
end
wire [160:0] a_sh      = {mz, 108'd0} >> a_dist[7:0];
wire        algn_st    = ~a_pin & ~a_lost[13] & lost_any;
/* synthesis translate_off */
logic [161:0] algn_ref;
always_comb algn_ref = align_z(mz, algn_sr);
always_ff @(posedge clk)
	if (~reset & (fstate == F_ALGN) & (algn_st != algn_ref[0]))
		$fatal(1, "fadd's sticky bit differs from the shifter's");
/* synthesis translate_on */
wire [160:0] algn_zal  = a_pin ? {mz, 108'd0} : a_big ? 161'd0 : a_sh;
wire [7:0]  add_lz_eff = (sr < add_plz) ? sr : add_plz;
// An effective subtraction of terms at least two places apart loses at most
// one place: count for the larger term's top (S_NORM corrects the one).
// The addend's top 160 - sr is two above the product's when sr <= plz - 2;
// the product's two above the addend's when sr >= plz + 2.
wire        sub_z_big  = (sr <= add_plz - 8'd2);
wire        sub_p_big  = (sr >= add_plz + 8'd2);
wire [7:0]  sub_lz     = sub_z_big ? (sr + 8'd1) : (add_plz + 8'd1);

// ---- normalise -------------------------------------------------------------
logic [7:0]  lz_q;
logic        rzero_q;      // exactly zero

// the count, in two cycles: the first group of 16 bits that is not zero, then
// its leading zeros (ones pad the end, so that a zero sum counts 162)
wire [175:0] lz_pad = {r_q, 14'h3FFF};
logic [3:0]  lz_grp, lz_grp_q;
logic [15:0] lz_bits_q;
logic [3:0]  lz_fine;
always_comb begin
	lz_grp = 4'd10;
	for (int g = 10; g >= 0; g--)
		if (|lz_pad[175 - 16*g -: 16]) lz_grp = 4'(g);
	lz_fine = 4'd0;
	for (int k = 0; k < 16; k++)
		if (lz_bits_q[k]) lz_fine = 4'd15 - 4'(k);
end

wire [161:0] norm_raw = r_q << lz_q;
// An effective addition's count assumed a carry into the place above, an
// effective subtraction's no lost place: one more place when the top is
// zero (every other count is exact).
// Select the leading bit independently of the barrel shifter. Compare
// the group and bit in parallel so the correction can steer both the
// significand and sticky bits as soon as the shift finishes.
wire [175:0] top_window = {r_q, 14'd0};
wire [15:0] top_mask = 16'h8000 >> lz_q[3:0];
logic [10:0] top_groups;
always_comb
	for (int g = 0; g < 11; g++)
		top_groups[g] = (lz_q[7:4] == 4'(g)) & (|(top_window[175-16*g -: 16] & top_mask));
(* keep = "true" *) wire norm_msb = |top_groups;
wire         n_fix = ~norm_msb & ~rzero_q;
/* synthesis translate_off */
always_ff @(posedge clk)
	if (~reset & (norm_msb != norm_raw[161]))
		$fatal(1, "normalization correction differs from the shifted top bit");
/* synthesis translate_on */
wire [161:0] norm  = n_fix ? {norm_raw[160:0], 1'b0} : norm_raw;
// The sticky bits: any of norm_raw's low k bits, which are r_q's bits below
// k - lz_q, tested there under a mask beside the shift, not behind it. With
// n_fix the shifted sum has one bit fewer below the rounding point: that is
// what is tested, the bit between them added for the other case.
function automatic logic st_below(input logic [161:0] r, input logic [7:0] k, input logic [7:0] lz);
	logic signed [8:0] n;          // so many low bits of r
	logic [15:0]       fine;
	logic [175:0]      v;
	begin
		n    = $signed({1'b0, k}) - $signed({1'b0, lz});
		fine = ~(16'hFFFF << n[3:0]);
		v    = {14'd0, r};
		st_below = 1'b0;
		for (int g = 0; g < 11; g++)
			if (~n[8]) begin
				if (n[7:4] > 4'(g))       st_below = st_below | (|v[16*g +: 16]);
				else if (n[7:4] == 4'(g)) st_below = st_below | (|(v[16*g +: 16] & fine));
			end
	end
endfunction
wire st_w1 = st_below(r_q, 8'd97, lz_q);
wire st_r1 = st_below(r_q, n_c.sgl ? 8'd136 : 8'd107, lz_q);
wire st_w0 = st_w1 | norm_raw[97];
wire st_r0 = st_r1 | (n_c.sgl ? norm_raw[136] : norm_raw[107]);
/* synthesis translate_off */
always_ff @(posedge clk)
	if (~reset & v_n & ~n_c.sp & (lzc_q == 2'd0) &
	    ((st_w1 != (|norm_raw[96:0])) | (st_r1 != (n_c.sgl ? |norm_raw[135:0] : |norm_raw[106:0]))))
		$fatal(1, "the masked sticky bits differ from the shifted sum's");
/* synthesis translate_on */

// exponent of the leading one, and where rounding happens: made for
// both n_fix values beside the shifter, n_fix (the shifted top bit) then
// only selecting, so that no adder or compare follows the shift
wire signed [13:0] emin    = n_c.sgl ? -14'sd126 : -14'sd1022;
wire signed [13:0] top0    = e_win_n + 14'sd161 - $signed({6'd0, lz_q});
wire signed [13:0] top1    = top0 - 14'sd1;
wire               tiny0   = (top0 < emin);
wire               tiny1   = (top1 < emin);
// (each a sum of its own, from the registers)
wire signed [13:0] lz_e    = $signed({6'd0, lz_q}) - e_win_n;                       // top0 = 161 - lz_e
wire signed [13:0] k_under = n_c.sgl ? -14'sd287 : -14'sd1183;                      // emin - 161
wire signed [13:0] under0  = $signed({6'd0, lz_q}) - e_win_n + k_under;
wire signed [13:0] under1  = $signed({6'd0, lz_q}) - e_win_n + (k_under + 14'sd1);
wire signed [13:0] ipos0   = $signed({6'd0, lz_q}) - e_win_n - 14'sd98;             // 63 - top0
wire signed [13:0] ipos1   = $signed({6'd0, lz_q}) - e_win_n - 14'sd97;
wire signed [13:0] k_drop  = n_c.sgl ? -14'sd247 : -14'sd1172;                      // ... + 40, + 11
wire signed [13:0] drop0   = $signed({6'd0, lz_q}) - e_win_n + k_drop;
wire signed [13:0] drop1   = $signed({6'd0, lz_q}) - e_win_n + (k_drop + 14'sd1);
/* synthesis translate_off */
always_ff @(posedge clk)
	if (~reset & v_n & ((under0 != emin - top0) | (ipos0 != 14'sd63 - top0) | (lz_e != 14'sd161 - top0)))
		$fatal(1, "the places to drop differ from the exponent's");
/* synthesis translate_on */
wire signed [13:0] top     = n_fix ? top1 : top0;
wire               tiny    = n_fix ? tiny1 : tiny0;
// ... and so the places to drop: an integer's units place goes to bit 0, a
// denormal is rounded at its format's smallest place (so many below: under)
function automatic logic [6:0] l_of(input fctl_t cc, input logic t, input logic signed [13:0] un, input logic signed [13:0] ip,
                                 input logic [6:0] dr);
	if (cc.int_)                 l_of = ip[13] ? 7'd0 : (ip > 14'sd65) ? 7'd65 : ip[6:0];
	else if (t & ~cc.en[B_UE]) begin
		if (cc.sgl)              l_of = (un > 14'sd25) ? 7'd65 : dr;
		else                    l_of = (un > 14'sd54) ? 7'd65 : dr;
	end
	else                        l_of = cc.sgl ? 7'd40 : 7'd11;
endfunction
wire [6:0] l_of0   = l_of(n_c, tiny0, under0, ipos0, drop0[6:0]);
wire [6:0] l_of1   = l_of(n_c, tiny1, under1, ipos1, drop1[6:0]);
// (tiny for either place of the top: a shift too many finds the same bits)
wire       shf_need = v_n & ~n_c.sp & (n_c.int_ | ((tiny0 | tiny1) & ~n_c.en[B_UE]));
wire [4:0] tc_of0  = (under0 > 14'sd24) ? 5'd24 : under0[4:0];
wire [4:0] tc_of1  = (under1 > 14'sd24) ? 5'd24 : under1[4:0];
wire signed [13:0] top_up0 = top0 + (n_c.sgl ? 14'sd192 : 14'sd1536);
wire signed [13:0] top_up1 = top1 + (n_c.sgl ? 14'sd192 : 14'sd1536);

logic [63:0]        w_q;       // normalised, leading one at bit 63
logic               w_sticky;
logic signed [13:0] top_q;
logic               tiny_q;    // below the normal range before rounding
logic               den_q;     // delivered denormalised
logic [6:0]         l_q;       // bits dropped below the rounding point
logic [4:0]         tc_q;      // single precision: places denormalised, 24 at most

// ---- shift so the last kept bit is bit 0 -----------------------------------
wire [128:0] sh_x = {w_q, 65'd0} >> l_q;

logic [63:0] k_q;          // kept bits
logic        rb_q;         // first dropped bit
logic        sk_q;         // any later bit

// ---- divide ----------------------------------------------------------------
// Restoring, radix 4, a step a cycle. The operands are normalised, so the
// first quotient bit is 0 or 1; every cycle after that produces two more (28
// steps for a double, 14 for a single).
logic [52:0] d_rem;
logic [54:0] d_three;      // 3 * divisor
logic [56:0] d_quo;
logic [4:0]  d_cnt;

wire [55:0] d_r4 = {1'b0, d_rem, 2'b00};
wire [55:0] d_t1 = d_r4 - {3'd0, mz};
wire [55:0] d_t2 = d_r4 - {2'd0, mz, 1'b0};
wire [55:0] d_t3 = d_r4 - {1'b0, d_three};

logic [1:0]  d_digit;
wire [53:0] d_first = {1'b0, mx} - {1'b0, mz};     // the first step
logic [52:0] d_next;

always_comb begin
	if (~d_t3[55])      begin d_digit = 2'd3; d_next = d_t3[52:0]; end
	else if (~d_t2[55]) begin d_digit = 2'd2; d_next = d_t2[52:0]; end
	else if (~d_t1[55]) begin d_digit = 2'd1; d_next = d_t1[52:0]; end
	else                begin d_digit = 2'd0; d_next = d_r4[52:0]; end
end

wire [56:0] d_quo_next = {d_quo[54:0], d_digit};

// ---- reciprocal square root estimate ---------------------------------------
// Seven fraction bits, by the low bit of the exponent and the top four
// fraction bits: 1/sqrt at the middle of each interval, rounded to nearest.
// Eight entries are confirmed by a real 604; see fpmodel.py.
function automatic logic [6:0] rsqrte_table(input logic [4:0] index);
	begin
		case (index)
			5'd0:  rsqrte_table = 7'h7C;  5'd1:  rsqrte_table = 7'h75;
			5'd2:  rsqrte_table = 7'h6E;  5'd3:  rsqrte_table = 7'h68;
			5'd4:  rsqrte_table = 7'h62;  5'd5:  rsqrte_table = 7'h5D;
			5'd6:  rsqrte_table = 7'h58;  5'd7:  rsqrte_table = 7'h53;
			5'd8:  rsqrte_table = 7'h4F;  5'd9:  rsqrte_table = 7'h4B;
			5'd10: rsqrte_table = 7'h47;  5'd11: rsqrte_table = 7'h43;
			5'd12: rsqrte_table = 7'h40;  5'd13: rsqrte_table = 7'h3D;
			5'd14: rsqrte_table = 7'h39;  5'd15: rsqrte_table = 7'h36;
			5'd16: rsqrte_table = 7'h32;  5'd17: rsqrte_table = 7'h2D;
			5'd18: rsqrte_table = 7'h28;  5'd19: rsqrte_table = 7'h24;
			5'd20: rsqrte_table = 7'h20;  5'd21: rsqrte_table = 7'h1C;
			5'd22: rsqrte_table = 7'h19;  5'd23: rsqrte_table = 7'h15;
			5'd24: rsqrte_table = 7'h12;  5'd25: rsqrte_table = 7'h0F;
			5'd26: rsqrte_table = 7'h0D;  5'd27: rsqrte_table = 7'h0A;
			5'd28: rsqrte_table = 7'h08;  5'd29: rsqrte_table = 7'h05;
			5'd30: rsqrte_table = 7'h03;  default: rsqrte_table = 7'h01;
		endcase
	end
endfunction

wire signed [13:0] rsq_top  = ez + 14'sd52;                   // operand is 1.f * 2**rsq_top
wire signed [13:0] rsq_half = rsq_top >>> 1;
wire signed [13:0] rsq_exp  = -rsq_half - 14'sd1;             // odd and even alike
wire [10:0]        rsq_bexp = rsq_exp[10:0] + 11'd1023;

// ---- round and pack --------------------------------------------------------
logic        rr_sign, rr_zero;      // R's sign, and an exact zero
logic [63:0] rnd_result;
logic [31:0] rnd_set;
logic        rnd_fr;
logic        rnd_fi;
logic        rnd_den;

// non-IEEE mode: a result that would be denormalised becomes a signed zero
wire ni_flush = den_q & r_c.en[2] & ~rr_zero;

always_comb begin : round_pack
	logic        sign;
	logic        inexact;
	logic        up;
	logic [64:0] kr;
	logic        to_inf;
	logic        ovf;
	logic        carry;
	logic signed [13:0] e_res, e_nrm;
	logic signed [13:0] b14;      // biased exponent, in the wider internal range
	logic [10:0] bexp;
	logic [51:0] frac;
	logic [24:0] snorm;
	logic        is_zero;
	logic [31:0] ival;
	logic        iovf;

	sign    = rr_sign;
	inexact = rb_q | sk_q;
	case (r_c.rn)
		2'b00:   up = rb_q & (sk_q | k_q[0]);
		2'b01:   up = 1'b0;
		2'b10:   up = inexact & ~sign;
		default: up = inexact & sign;
	endcase
	kr = {1'b0, k_q} + {64'd0, up};

	to_inf = (r_c.rn == 2'b00) | ((r_c.rn == 2'b10) & ~sign) | ((r_c.rn == 2'b11) & sign);

	rnd_set = 32'd0;
	rnd_fr  = up;
	rnd_fi  = inexact;
	rnd_den = 1'b0;
	ovf     = 1'b0;
	carry   = 1'b0;
	e_res   = top_q;
	e_nrm   = top_q;
	b14     = 14'sd0;
	bexp    = 11'd0;
	frac    = 52'd0;
	snorm   = 25'd0;
	is_zero = 1'b0;
	ival    = 32'd0;
	iovf    = 1'b0;

	if (r_c.int_) begin
		// magnitude above 2**31 - 1, or above 2**31 for a negative value
		iovf = sign ? ((|kr[64:32]) | (kr[31] & (|kr[30:0]))) : (|kr[64:31]);
		if (iovf)      ival = sign ? 32'h80000000 : 32'h7FFFFFFF;
		else if (sign) ival = 32'd0 - kr[31:0];
		else           ival = kr[31:0];
		rnd_result = {31'h7FFC0000, sign & (ival == 32'd0), ival};
		rnd_set[B_VXCVI] = iovf;
		rnd_fr = up & ~iovf;
		rnd_fi = inexact & ~iovf;
		rnd_set[B_XX] = rnd_fi;
	end
	else begin
		// The exponent field, from the biased exponent in the wider internal
		// range: bits 9-0 as they are and bit 10 as bit 11 XOR bit 10. The
		// identity for every exponent in range; outside it (an enabled
		// underflow or overflow in single precision whose adjusted exponent
		// still does not fit a double) it is what a 604 delivers (measured).
		if (r_c.sgl) begin
			// A single-precision denormal is delivered as a normalised
			// double: shift the rounded bits back up to find it.
			snorm   = kr[24:0] << (den_q ? tc_q : 5'd0);
			carry   = snorm[24];
			// (a normal result's exponent, and whether it is too large, without
			// waiting for the denormals' shift)
			e_nrm   = top_q + $signed({13'd0, kr[24]});
			e_res   = den_q ? (-14'sd126 - $signed({9'd0, tc_q}) + $signed({13'd0, carry})) : e_nrm;
			frac    = {carry ? 23'd0 : snorm[22:0], 29'd0};
			is_zero = ~up & (k_q[24:0] == 25'd0);     // (as kr, without waiting for it)
			ovf     = ~den_q & (e_nrm > 14'sd127);
			if (ovf & r_c.en[B_OE]) e_res = e_res - 14'sd192;
			b14     = e_res + 14'sd1023;
			bexp    = {b14[11] ^ b14[10], b14[9:0]};
			rnd_den = den_q & (e_res < -14'sd126);    // (rounding can carry into the smallest normal)
		end
		else if (den_q) begin
			// double-precision denormal: held as it is
			frac    = kr[51:0];
			bexp    = {10'd0, kr[52]};
			is_zero = ~up & (k_q[52:0] == 53'd0);
			rnd_den = ~kr[52];
		end
		else begin
			carry   = kr[53];
			e_res   = top_q + $signed({13'd0, carry});
			frac    = carry ? 52'd0 : kr[51:0];
			ovf     = (e_res > 14'sd1023);
			if (ovf & r_c.en[B_OE]) e_res = e_res - 14'sd1536;
			b14     = e_res + 14'sd1023;
			bexp    = {b14[11] ^ b14[10], b14[9:0]};
		end

		if (rr_zero)
			// an exact zero sum: positive, except when rounding down
			rnd_result = {(r_c.en[1:0] == 2'b11) ^ r_c.neg, 63'd0};
		else if (is_zero | ni_flush)
			rnd_result = {sign ^ r_c.neg, 63'd0};
		else if (ovf & ~r_c.en[B_OE]) begin
			if (to_inf)     rnd_result = {sign ^ r_c.neg, 11'h7FF, 52'd0};
			else if (r_c.sgl) rnd_result = {sign ^ r_c.neg, 63'h47EFFFFFE0000000};
			else            rnd_result = {sign ^ r_c.neg, 63'h7FEFFFFFFFFFFFFF};
		end
		else
			rnd_result = {sign ^ r_c.neg, bexp, frac};

		// A disabled overflow is always inexact. FR is left as the rounding
		// of the significand set it, which is what the 604 does. A result
		// flushed in non-IEEE mode is an inexact underflow, exact or not.
		rnd_fi = inexact | (ovf & ~r_c.en[B_OE]) | ni_flush;
		rnd_set[B_OX] = ovf;
		rnd_set[B_XX] = rnd_fi;
		rnd_set[B_UX] = tiny_q & (r_c.en[B_UE] | inexact | ni_flush);

		if (ni_flush) begin
			rnd_fr  = 1'b0;
			rnd_den = 1'b0;
		end
		if (rr_zero) begin
			rnd_set = 32'd0;
			rnd_fr  = 1'b0;
			rnd_fi  = 1'b0;
			rnd_den = 1'b0;
		end
	end
end

// ---- sequencing ------------------------------------------------------------
wire op_compare = (ictl.op == FPU_CMPU) | (ictl.op == FPU_CMPO);
// a request arrives: the front is free, or its first stage moves on now. A
// move or select (answered from no state) and a compare wait until nothing
// is under way.
// (a denormal operand, found behind the requester's forwarding, sends the
// operation to the normaliser from its first state, a cycle later: pre_q)
logic pre_q;
wire st1      = ((fstate == F_MUL1) | (fstate == F_ALGN)) & ~pre_q;
wire front_ok = (fstate == F_IDLE) | (st1 & ~hold);
// ... and so does any operation the requester waits for itself, which can then
// be flushed with the whole unit
assign req_ready = (op_simple | req_own) ? ((fstate == F_IDLE) & empty) : front_ok;
wire take     = req_valid & req_ready;
wire start    = take & ~op_simple;
/* synthesis translate_off */
always_ff @(posedge clk)
	if (~reset & start & ((a_x != (a_ez ? 14'd1 : {3'b000, ia[62:52]})) |
	                      (b_x != (b_ez ? 14'd1 : {3'b000, ib[62:52]}))))
		$fatal(1, "the effective FP exponents differ");
/* synthesis translate_on */
wire need_pre = (use_a & a_den) | (use_b & b_den) | (use_c & c_den);
wire sb_eff   = b_s ^ op_sub;                                             // sign frB contributes with
wire s_prod   = a_s ^ c_s;

logic sp_check;   // the front's operation has not been looked at for a special result
wire  sp_any   = sp_check & sp_valid;
wire  hand_sp  = sp_any & empty;                     // straight to the answer
wire  sp_found = sp_any & ~empty;                    // in its turn

// what enters each stage as the pipeline moves
wire algn_a  = (fstate == F_ALGN) & ~pre_q & ~v_m;            // the front's fadd straight into A
wire m_to_n  = v_m & m_alone & ~v_a;                 // M's product straight into N
wire div_n   = (fstate == F_DIV) & (d_cnt == 5'd0) & ~sp_check & ~v_m & ~v_a;
// results that go to the answer without the pipeline, once it is empty
wire hand_cmp = (fstate == F_OPND) & empty;
wire hand_rsq = (fstate == F_RSQ) & ~sp_check & empty;

always_ff @(posedge clk) begin
	// ---- the front -----------------------------------------------------------
	case (fstate)
	F_PREA: begin
		pre_lz_q  <= pre_lz;
		pre_phase <= ~pre_phase;
		if (pre_phase) begin
			mx <= pre_out;
			ex <= ex - pre_adj;
			fstate <= F_PREB;
		end
	end

	F_PREB: begin
		pre_lz_q  <= pre_lz;
		pre_phase <= ~pre_phase;
		if (pre_phase) begin
			mz <= pre_out;
			ez <= ez - pre_adj;
			fstate <= F_PREC;
		end
	end

	F_PREC: begin
		pre_lz_q  <= pre_lz;
		pre_phase <= ~pre_phase;
		if (pre_phase) begin
			my <= pre_out;
			ey <= ey - pre_adj;
			fstate <= f_div ? F_DIV0 : f_rsq ? F_RSQ : F_MUL1;
		end
	end

	F_DIV0: begin
		// operands are normalised: the quotient is in (1/2, 2)
		if (~d_first[53]) begin
			d_rem <= d_first[52:0];
			d_quo <= 57'd1;
		end
		else begin
			d_rem <= mx;
			d_quo <= 57'd0;
		end
		d_three <= {2'b00, mz} + {1'b0, mz, 1'b0};
		d_cnt   <= f_c.sgl ? 5'd13 : 5'd27;       // steps, less one
		fstate  <= F_DIV;
	end

	F_DIV: begin
		// (the last step is not taken: the quotient and the remainder go to
		// N from d_quo_next and d_next as they stand)
		if (d_cnt != 5'd0) begin
			d_rem <= d_next;
			d_quo <= d_quo_next;
			d_cnt <= d_cnt - 5'd1;
		end
		else if (div_n & ~hold) fstate <= F_IDLE;
	end

	F_SPEC: if (~hold) fstate <= F_IDLE;
	default: ;
	endcase
	if (pre_q) begin
		pre_q  <= 1'b0;
		fstate <= F_PREA;
	end
	if (hand_cmp | hand_rsq | (hand_sp & ~st1)) fstate <= F_IDLE;

	// The special results: of an operation that enters the pipeline now, in
	// spx beside it; in the front's other states the operation stops there
	// and enters as a special one
	if (~hold) begin
		spx     <= '{sp_result, sp_set, sp_fprf_we};
		spx_v   <= (st1 & sp_found) | (fstate == F_SPEC);
		if (fstate == F_SPEC) spx <= spx;
		if (sp_check) sp_check <= 1'b0;
		if (sp_found & ~st1) fstate <= F_SPEC;
		if (spx_v) begin
			sp_fifo[sp_w] <= spx;
			sp_w <= sp_w + 2'd1;
		end
	end

	// ---- M -------------------------------------------------------------------
	if (~hold) begin
		v_m    <= (st1 & ~algn_a & ~hand_sp) | (fstate == F_SPEC);
		m_c    <= f_c;
		m_c.sp <= sp_found | (fstate == F_SPEC);
		pp_ll <= c_round ? (my[27] ? {mx[26:0], 27'd0} : 54'd0) :
		                   {27'd0, mx[26:0]}  * {27'd0, my[26:0]};
		pp_lh <= {26'd0, mx[26:0]}  * {27'd0, my[52:27]};
		pp_hl <= c_round ? (my[27] ? {mx[52:27], 27'd0} : 53'd0) :
		                   {27'd0, mx[52:27]} * {26'd0, my[26:0]};
		pp_hh <= {26'd0, mx[52:27]} * {26'd0, my[52:27]};
		// (no addend: as one shifted out below the product)
		e_win_f <= pin_z ? (ez - 14'sd108) : e_prod;
		sr_f    <= pin_z ? 8'd0 : (z_zero | (e_dist > 14'sd163)) ? 8'd163 : e_dist[7:0];
		m_mz    <= mz;
		m_sp    <= s_p_f;
		m_sz    <= s_z_f;
		m_alone <= z_zero & ~p_zero;
	end

	// ---- A -------------------------------------------------------------------
	if (~hold) begin
		v_a <= (algn_a & ~hand_sp) | (v_m & ~m_to_n);
		if (~v_m) begin
			// The product is a * 1.0 exactly: the operand at bits 104-52, as M
			// would sum it. The distance and the aligned addend in one cycle
			// (the exponents are registers here).
			a_c    <= f_c;
			a_c.sp <= sp_found;
			s_p    <= s_p_f;
			s_z    <= s_z_f;
			e_win  <= a_pin ? (ez - 14'sd108) : e_prod;
			sr     <= z_zero & ~p_zero ? 8'd163 : algn_sr;
			p_q    <= {1'b0, mx, 52'd0};
			zal    <= algn_zal;
			zst    <= algn_st;
		end
		else begin
			a_c   <= m_c;
			s_p   <= m_sp;
			s_z   <= m_sz;
			e_win <= e_win_f;
			sr    <= sr_f;
			p_q   <= p_sum;
			{zal, zst} <= align_z(m_mz, sr_f);
		end
	end

	// ---- N -------------------------------------------------------------------
	if (~hold) begin
		v_n   <= v_a | m_to_n | div_n;
		lzc_q <= 2'd0;
		hold_q <= shf_need;
		if (v_a) begin
			n_c      <= a_c;
			e_win_n  <= e_win;
			r_q      <= r_next;
			r_sign   <= r_next_sign;
			r_sticky <= zst;
			rzero_q  <= 1'b0;
			if (add_fast & (|add_win)) lz_q <= add_lz;
			// an effective addition cannot cancel: the sum's leading one is at
			// the larger term's top place or one above; count for the place
			// above, and N shifts once more if that is zero
			else if (~eff_sub) lz_q <= add_lz_eff;
			else if (sub_z_big | sub_p_big) lz_q <= sub_lz;
			else begin
				lzc_q <= {1'b0, ~a_c.sp};
				if (~a_c.sp) hold_q <= 1'b1;
			end
		end
		else if (v_m) begin
			// no addend (fmul): the product is the sum, its top at bit 105 or
			// 104 (normalised operands)
			n_c      <= m_c;
			e_win_n  <= e_win_f;
			r_q      <= {56'd0, p_sum};
			r_sign   <= m_sp;
			r_sticky <= 1'b0;
			lz_q     <= p_sum[105] ? 8'd56 : 8'd57;
			rzero_q  <= 1'b0;
		end
		else begin
			// the first quotient bit lands on window bit 161; the quotient of
			// normalised operands is in (1/2, 2), so it or the next is the top
			n_c      <= f_c;
			e_win_n  <= ex - ez - 14'sd161;
			r_q      <= f_c.sgl ? {d_quo_next[28:0], 133'd0} : {d_quo_next, 105'd0};
			r_sign   <= s_p_f;
			r_sticky <= (d_next != 53'd0);
			lz_q     <= {7'd0, ~(f_c.sgl ? d_quo_next[28] : d_quo_next[56])};
			rzero_q  <= 1'b0;
		end
	end
	if (lzc_q[0]) begin
		lz_grp_q  <= lz_grp;
		lz_bits_q <= lz_pad[175 - 16*lz_grp -: 16];
		rzero_q   <= (r_q == 162'd0) & ~r_sticky;
		lzc_q     <= 2'b10;
		hold_q    <= 1'b1;
	end
	if (lzc_q[1]) begin
		lz_q  <= {lz_grp_q, lz_fine};
		lzc_q <= 2'b00;
		hold_q <= 1'b0;
	end

	// ---- R -------------------------------------------------------------------
	if (~hold) begin
		v_r      <= v_n;
		r_c      <= n_c;
		rr_sign  <= r_sign;
		rr_zero  <= rzero_q;
		w_q      <= norm[161:98];
		w_sticky <= r_sticky | (n_fix ? st_w1 : st_w0);
		tiny_q   <= ~n_c.int_ & tiny;
		den_q    <= 1'b0;
		top_q    <= top;
		tc_q     <= 5'd0;
		l_q      <= n_fix ? l_of1 : l_of0;
		if (~n_c.int_ & tiny & ~n_c.en[B_UE]) begin
			// denormalise: round at the format's smallest place
			den_q <= 1'b1;
			tc_q  <= n_fix ? tc_of1 : tc_of0;
		end
		// an enabled underflow delivers the result with a biased exponent
		else if (~n_c.int_ & tiny) top_q <= n_fix ? top_up1 : top_up0;
		// The rounding point fixed (a normal result, or an enabled
		// underflow's): what the shift would find is a fixed slice of norm,
		// so round next. Integers and denormals are shifted first (shf_q).
		k_q   <= n_c.sgl ? {40'd0, norm[161:138]} : {11'd0, norm[161:109]};
		rb_q  <= n_c.sgl ? norm[137] : norm[108];
		sk_q  <= r_sticky | (n_fix ? st_r1 : st_r0);
		shf_q <= shf_need;
	end
	if (shf_q) begin
		k_q   <= sh_x[128:65];
		rb_q  <= sh_x[64];
		sk_q  <= w_sticky | (|sh_x[63:0]);
		shf_q <= 1'b0;
		if (~lzc_q[0]) hold_q <= 1'b0;
	end

	// ---- the answer ----------------------------------------------------------
	if (resp_ready) begin
		fin_v <= 1'b0;
		resp_queued <= 1'b0;
	end
	if (~hold & v_r) begin
		resp_queued <= ~r_c.own;
		fin_v       <= 1'b1;
		fin_own     <= r_c.own;
		fin_en      <= r_c.en;
		fin_compare <= 1'b0;
		fin_result  <= r_c.sp ? sp_out.result  : rnd_result;
		fin_set     <= r_c.sp ? sp_out.set     : rnd_set;
		fin_fprf_we <= r_c.sp ? sp_out.fprf_we : ~r_c.int_;
		fin_fr      <= ~r_c.sp & rnd_fr;
		fin_fi      <= ~r_c.sp & rnd_fi;
		fin_den     <= ~r_c.sp & rnd_den;
		if (r_c.sp) sp_r <= sp_r + 2'd1;
	end
	if (hand_cmp) begin
		resp_queued   <= 1'b0;
		fin_v         <= 1'b1;
		fin_own       <= 1'b1;
		fin_compare   <= 1'b1;
		fin_result    <= b_q;
		fin_cmp_fpscr <= cmp_fpscr;
		fin_cmp_set   <= cmp_set;
		fin_cmp_cr    <= cmp_cc;
	end
	if (hand_sp) begin
		resp_queued <= ~f_c.own;
		fin_v       <= 1'b1;
		fin_own     <= f_c.own;
		fin_en      <= f_c.en;
		fin_compare <= 1'b0;
		fin_result  <= sp_result;
		fin_set     <= sp_set;
		fin_fprf_we <= sp_fprf_we;
		fin_fr      <= 1'b0;
		fin_fi      <= 1'b0;
		fin_den     <= 1'b0;
	end
	if (hand_rsq) begin
		resp_queued <= ~f_c.own;
		fin_v       <= 1'b1;
		fin_own     <= f_c.own;
		fin_en      <= f_c.en;
		fin_compare <= 1'b0;
		fin_result  <= {1'b0, rsq_bexp, rsqrte_table({rsq_top[0], mz[51:48]}), 45'd0};
		fin_set     <= 32'd0;
		fin_fprf_we <= 1'b1;
		fin_fr      <= 1'b0;
		fin_fi      <= 1'b0;
		fin_den     <= 1'b0;
	end

	// ---- the request ---------------------------------------------------------
	// (its operands are taken whenever the front is free, so that the request,
	// behind EX's stall, enables only the state)
	if (front_ok) begin
		a_q       <= a;
		b_q       <= b;
		c_q       <= c;
		ka_q      <= cls_a;
		kb_q      <= cls_b;
		kc_q      <= cls_c;
		ctl_q     <= ctl;
		fpscr_i_q <= fpscr_in;
		f_c       <= '{req_own, 1'b0, op_sgl, op_int, op_neg, (ictl.op == FPU_CTIWZ) ? 2'b01 : ifpscr[1:0], ifpscr[7:0]};
		f_div     <= op_div;
		f_rsq     <= op_rsq;
		pre_phase <= 1'b0;
		sp_check  <= start;
		pre_q     <= 1'b0;
		fstate    <= F_IDLE;
		if (take & op_compare) fstate <= F_OPND;
		if (start) begin
			pre_q <= need_pre;
			if (op_div) fstate <= F_DIV0;
			else if (op_rsq) fstate <= F_RSQ;
			else if ((ictl.op == FPU_ADD) | (ictl.op == FPU_SUB)) fstate <= F_ALGN;
			else             fstate <= F_MUL1;
		end
	end
	if (front_ok) begin
		// x * y + z
		mx <= a_m;  ex <= a_e;
		a_dist <= a_x - b_x + 14'sd56;
		a_over <= a_x - b_x - 14'sd108;
		a_lost <= a_x - b_x - 14'sd52;
		my <= c_m;  ey <= c_e;
		mz <= b_m;  ez <= b_e;
		s_p_f  <= s_prod;
		s_z_f  <= sb_eff;
		p_zero <= a_zero | c_zero;
		z_zero <= b_zero;

		case (ictl.op)
		FPU_ADD, FPU_SUB: begin        // a * 1 + b
			my <= 53'h10000000000000;  ey <= -14'sd52;
			s_p_f  <= a_s;
			p_zero <= a_zero;
		end
		FPU_MUL: begin                 // a * c, no addend
			mz     <= 53'd0;
			s_z_f  <= s_prod;
			z_zero <= 1'b1;
		end
		FPU_DIV: begin                 // a / b
			s_p_f <= a_s ^ b_s;
		end
		FPU_RES: begin                 // 1 / b
			mx    <= 53'h10000000000000;  ex <= -14'sd52;
			s_p_f <= b_s;
		end
		FPU_RSP, FPU_CTIW, FPU_CTIWZ: begin   // b alone
			mx     <= 53'd0;
			s_p_f  <= b_s;
			s_z_f  <= b_s;
			p_zero <= 1'b1;
		end
		default: ;
		endcase
	end

	// (the flush a cycle late, from a register: it comes from the pipeline's
	// redirect, which was then in front of these state machines; the pipeline
	// is empty in the cycle after a redirect, so the killed operation's one
	// more cycle is not seen, and no request comes; the 66 MHz work, 2026-10-24)
	flush_q <= flush & ~reset;
	if (take & req_own & ~req_simple) own_in <= 1'b1;
	else if ((fin_v & resp_ready) | flush_q) own_in <= 1'b0;
	if (reset | (flush_q & own_in)) begin
		own_in   <= 1'b0;
		fstate   <= F_IDLE;
		sp_check <= 1'b0;
		pre_q    <= 1'b0;
		spx_v    <= 1'b0;
		sp_w     <= 2'd0;
		sp_r     <= 2'd0;
		{v_m, v_a, v_n, v_r, fin_v} <= 5'd0;
		resp_queued <= 1'b0;
		lzc_q    <= 2'd0;
		shf_q    <= 1'b0;
		hold_q   <= 1'b0;
	end
end

assign pipe_ok    = front_ok;
assign req_simple = op_simple & ~op_compare;
assign resp_back  = fin_v;
assign resp_own   = fin_v ? fin_own : simple_rdy;

// ---- response --------------------------------------------------------------
// An enabled invalid operation or zero divide leaves the target register and
// the result class alone.
// (found as the answer's registers are loaded: it chooses whether the result
// is written, so what is forwarded from it)
function automatic logic suppress_of(input logic [31:0] set, input logic [7:0] en);
	suppress_of = ((|(set & VX_ALL)) & en[B_VE]) | (set[B_ZX] & en[B_ZE]);
endfunction
logic fin_supp;
wire  done_suppress = fin_supp;
always_ff @(posedge clk) begin
	if (~hold & v_r)  fin_supp <= suppress_of(r_c.sp ? sp_out.set : {23'd0, rnd_set[B_VXCVI], 8'd0}, r_c.en);
	if (hand_sp)      fin_supp <= suppress_of(sp_set, f_c.en);
	if (hand_rsq)     fin_supp <= 1'b0;
end
/* synthesis translate_off */
always_ff @(posedge clk)
	if (~reset & fin_v & ~fin_compare & (fin_supp != suppress_of(fin_set, fin_en)))
		$fatal(1, "the registered suppression of the result differs");
/* synthesis translate_on */
wire [31:0] done_fpscr = fpscr_update({fpscr_in[31:8], fin_en}, fin_set, 1'b1,
                                      fin_fr & ~done_suppress, fin_fi & ~done_suppress,
                                      fin_fprf_we & ~done_suppress, fprf_of(fin_result, fin_den));

always_comb begin
	// the FPSCR effects on their own (what fpscr_out applies to the FPSCR),
	// for a requester committing the answer against a later FPSCR
	set_out     = 32'd0;
	fr_out      = 1'b0;
	fi_out      = 1'b0;
	fprf_we_out = 1'b0;
	fprf_out    = fprf_of(fin_result, fin_den);
	cmp_out     = 1'b0;
	if (fin_v) begin
		// (the answer is the back's, for whoever asked first: the requester
		// keeps the order)
		resp_valid = 1'b1;
		result     = fin_result;
		result_we  = fin_compare | ~done_suppress;
		fpscr_out  = fin_compare ? fin_cmp_fpscr : done_fpscr;
		cr_out     = fin_compare ? fin_cmp_cr : done_fpscr[31:28];
		cmp_out    = fin_compare;
		if (fin_compare) begin
			set_out     = fin_cmp_set;
			fprf_we_out = 1'b1;
			fprf_out    = {1'b0, fin_cmp_cr};
		end
		else begin
			set_out     = fin_set;
			fr_out      = fin_fr & ~done_suppress;
			fi_out      = fin_fi & ~done_suppress;
			fprf_we_out = fin_fprf_we & ~done_suppress;
		end
	end
	else begin
		// (without the request: it stays until answered, so what let it in a
		// cycle ago still holds, unless an interrupt took its instruction, and
		// then nobody takes the answer)
		resp_valid = simple_rdy;
		result     = simple_result;
		result_we  = 1'b1;
		// Compare answers from fin_* only. Keep its speculative condition
		// and exception update off the requester's commit/redirect network;
		// the registered fields above carry the valid response.
		fpscr_out  = op_compare ? ifpscr : simple_fpscr;
		cr_out     = op_compare ? ifpscr[31:28] : simple_cr;
	end
	fex = fpscr_out[30];
end

endmodule
