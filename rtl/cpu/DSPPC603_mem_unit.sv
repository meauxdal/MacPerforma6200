//============================================================================
//
//  DSPPC603 - PowerPC 603-class CPU core
//  Data memory access unit
//
//  Turns one load or store into one or two word-aligned bus accesses, and
//  converts between register values and bytes in memory (big-endian,
//  byte-reversed, sign-extended, or the left-justified bytes of the string
//  instructions).
//
//    1 to 4 bytes   at any address; two bus accesses if a word boundary is
//                   crossed
//    8 bytes        a double, at a word-aligned address only (the 604 takes
//                   an alignment exception otherwise); one access on a
//                   wide cache hit, otherwise two word accesses
//    kind           other than a load or store (the cache instructions): one
//                   request, which the cache carries out; no data moves
//
//  Handshake: a request is accepted with req_valid and req_ready. Its
//  response is high for one cycle. A store has been written, and a load's
//  rdata is valid, in that cycle. With resp_fault the access was not made
//  (or only its first word was) and the requester takes a DSI. One more
//  request may be accepted while one is under way: it waits (two
//  descriptors, used in turn) and starts when the first has answered.
//  final_q says, from registers, that the access under way has been
//  granted its last bus access: it can no longer fault or be interrupted,
//  so later instructions may complete ahead of its answer.
//
//  Bus: word-aligned address, four byte enables. be[3] and bits 31:24 are the
//  byte at the lowest address. req is held with a stable request until a
//  cycle with gnt; one rvalid follows each granted request, at least one
//  cycle later. rvalid with fault means the word could not be translated.
//
//============================================================================

module DSPPC603_mem_unit
#(
	parameter int WAYS = 2       // the data cache's
)
(
	input  logic        clk,
	input  logic        reset,

	input  logic        req_valid,
	input  logic        we,
	input  DSPPC603_pkg::ck_t kind,
	input  logic [31:0] addr,
	input  logic [3:0]  nbytes,      // 1 to 4, or 8
	input  logic        sext,        // load: sign-extend a halfword
	input  logic        brev,        // byte-reversed
	input  logic        ljust,       // string: bytes at the top of the register
	input  logic [63:0] wdata,       // value to store, 8 bytes
	input  logic [31:0] wdata_w,     // ... fewer
	input  logic [1:0]  st_off,      // addr[1:0], for the store's placement
	input  logic        conv,        // ... a double to store as a single (stfs)
	input  logic [31:0] wconv,       // ... that single (converted by the caller)
	output logic        req_ready,
	output logic        pending_ungranted, // accepted descriptor with no bus side effect
	output logic        final_q,           // the access under way has had its last grant

	output logic        resp_valid,
	output logic        resp_hit, resp_miss, // resp_valid if the cache's lookup hits (dbus_hit), if it misses
	output logic        resp_fault,
	output logic [63:0] rdata,       // value loaded (low word unless 8 bytes)
	output logic [WAYS-1:0][63:0] rdata_w,  // rdata as each way would give it, dbus_way_sel choosing
	output logic        rden,        // ... a word that is a denormal single (lfs: an aligned word, the cache's as it is)

	output logic        dbus_req_dir, dbus_req_held, // dbus_req: this cycle's request passed through, or a descriptor's
	output logic        dbus_held_same,  // the held request was on the bus in the last cycle too (direct or held)
	output logic        dbus_req,
	output logic        dbus_we,
	output DSPPC603_pkg::ck_t dbus_kind,
	output logic [29:0] dbus_addr,
	output logic [31:0] dbus_ea,     // original byte address of a held bus operation
	output logic        dbus_direct, // dbus_addr is addr itself (this cycle's request, passed through)
	// ... and its page as a choice of three, so that each can be matched first:
	// the next word's, else descriptor 0's or 1's
	output logic [19:0] held_page0, held_page1, held_page_next,
	output logic        held_is_next, held_is_1,
	output logic [29:0] dbus_addr_held, // dbus_addr when it is not: from the descriptor's registers only
	output logic [3:0]  dbus_be,
	output logic [31:0] dbus_wdata,  // in the answer's cycle, from the descriptor (the cache reads it then)
	output logic        dbus_wide,
	output logic [31:0] dbus_wdata_next,
	output logic        dbus_dir_slot, // a request accepted now would be passed through (registers)
	input  logic        dbus_dir_go,   // ... and, if there is one, is granted: found without it
	input  logic        dbus_gnt_held, // the held request is granted
	input  logic        dbus_sure,   // while answering (S_RSP0): the access is wide and the cache will answer it wide
	input  logic        dbus_unc_load, // ... : it is an uncached load, whose bus may end it in an error: not passed
	// the cache's answer before its choice of the way (see its ports)
	input  logic        dbus_hit, dbus_rv_hit, dbus_rv_miss, dbus_rwide_hit,
	input  logic [WAYS-1:0]       dbus_way_sel,
	input  logic [WAYS-1:0][31:0] dbus_way_data, dbus_way_next,
	input  logic        dbus_rvalid,
	input  logic        dbus_fault,
	input  logic [31:0] dbus_rdata,
	input  logic        dbus_rwide,
	input  logic [31:0] dbus_rdata_next
);

import DSPPC603_pkg::*;

typedef enum logic [2:0] {
	S_REQ0,      // descriptor slot empty; candidate first word may bypass
	S_HOLD0,     // accepted descriptor waiting for its first bus grant
	S_RSP0,
	S_REQ1,      // second word
	S_RSP1
} state_t;

state_t      state;
logic [31:0] word0_q;

// a descriptor, with the load's byte placement decoded when it is accepted
typedef struct packed {
	logic        we, brev, ljust;
	ck_t         kind;
	logic [31:0] addr;
	logic [29:0] next_word;
	logic [3:0]  nbytes;
	logic [3:0][7:0] load_select;
	logic [7:0]  sign_select;
	logic [3:0]  load_sext;
	logic [63:0] win;       // a store's bytes in a two-word window, placed as it is written
	logic        tw;        // two words (two_words_of), made as it is written
} desc_t;

// Two descriptors used in turn: cp names the one under way (or the next
// one, while idle). A request accepted while one is under way waits in the
// other (qv). Accepting writes the descriptor at a registered position, so
// the wide payload's enable does not wait for the cache's answer; only
// cp, qv and the state do.
(* ramstyle = "logic" *) desc_t desc [2];
logic        cp, qv;
desc_t       c;
assign c = desc[cp];

wire       dword     = c.nbytes[3];
// (each descriptor's, cp only selecting: it is in front of MEM's room)
function automatic logic two_words_of(input desc_t d);
	logic [2:0] l;
	l = {1'b0, d.addr[1:0]} + d.nbytes[2:0] - 3'd1;
	two_words_of = (d.kind == CK_WORD) & (d.nbytes[3] | l[2]);
endfunction
wire       two_words0 = desc[0].tw;
wire       two_words1 = desc[1].tw;
wire       two_words = cp ? two_words1 : two_words0;

// Present the candidate first word throughout its response phase, so the
// returning cache hit never selects an address before MMU translation.
// A two-word fallback returns to S_REQ0 before accepting the next access.
wire second = (state == S_REQ1);
wire saved = second | (state == S_HOLD0);
// (behind an access under way: its last word's answer, which a grant implies,
// the cache taking a request then only as it answers; checked below)
wire last_word  = ((state == S_RSP0) & (~two_words | dbus_sure)) | (state == S_RSP1);
wire first_slot = ~qv & ((state == S_REQ0) | last_word);
// The bus address may name what will be asked next, so that its page is
// matched by then: the second word, or the descriptor waiting
wire ahead_second = (state == S_RSP0) & ~last_word;
wire ahead_wait   = qv & last_word;
wire [31:0] bus_ea = saved ? c.addr : addr;
wire [3:0] bus_nbytes = saved ? c.nbytes : nbytes;
wire [2:0] bus_n = bus_nbytes[2:0];
wire bus_touch = ((saved ? c.kind : kind) != CK_WORD);

// ---- store: register value to bytes, first byte in bits 31:24 --------------
// The bytes are placed as the descriptor is written (75 MHz: that was in the
// cache's lookup cycle, in front of the merge into its line); the cache takes
// them in the cycle after the grant, S_RSP0 for the first word, S_RSP1 for the
// second. stfs's single comes converted by the caller; it is word-aligned.
logic [31:0] st_bytes;
always_comb begin
	if (brev)                    st_bytes = (nbytes[2:0] == 3'd4) ? {wdata_w[7:0], wdata_w[15:8], wdata_w[23:16], wdata_w[31:24]}
	                                                             : {wdata_w[7:0], wdata_w[15:8], 16'd0};
	else if (ljust)              st_bytes = wdata_w;
	else if (nbytes[2:0] == 3'd1) st_bytes = {wdata_w[7:0], 24'd0};
	else if (nbytes[2:0] == 3'd2) st_bytes = {wdata_w[15:0], 16'd0};
	else                         st_bytes = wdata_w;
end
wire [63:0] st_window = conv ? {wconv, 32'd0} : nbytes[3] ? wdata : ({st_bytes, 32'd0} >> {st_off, 3'b000});
/* synthesis translate_off */
always_ff @(posedge clk)
	if (~reset & req_valid & (kind == CK_WORD) & (st_off != addr[1:0])) $fatal(1, "a store's place differs from its address");
/* synthesis translate_on */

wire [63:0] wwin  = cp ? desc[1].win : desc[0].win;
wire [7:0]  ones  = ~(8'hFF >> bus_n);
wire [7:0]  bewin = bus_nbytes[3] ? 8'hFF : (ones >> bus_ea[1:0]);

// Admission depends on descriptor capacity, independently of translation
// and cache grants. A bypass hit retains one access per cycle; otherwise
// the accepted operation waits in MEM with its saved descriptor.
assign req_ready  = ~qv;
assign pending_ungranted = (state == S_HOLD0);
assign final_q    = last_word & ~dbus_unc_load;
// (EX's request is the last thing known in its cycle: whether it would be
// granted is found without it, and the two meet at the state and at the
// cache's r_v; 75 MHz, it went through the MMU and the cache and back)
assign dbus_dir_slot = first_slot;
assign dbus_req_dir  = ~reset & req_valid & first_slot;
assign dbus_req_held = ~reset & ((state == S_HOLD0) | (state == S_REQ1));
assign dbus_req   = dbus_req_dir | dbus_req_held;
always_ff @(posedge clk) dbus_held_same <= dbus_req | ahead_second | ahead_wait;
/* synthesis translate_off */
logic [29:0] held_addr_q;
always_ff @(posedge clk) begin
	held_addr_q <= dbus_addr;
	if (~reset & dbus_req_held & dbus_held_same & (dbus_addr != held_addr_q))
		$fatal(1, "a held request said to be the last cycle's is not");
end
/* synthesis translate_on */
assign dbus_we    = saved ? c.we : we;
assign dbus_kind  = saved ? c.kind : kind;
assign dbus_ea    = c.addr;
assign dbus_direct = ~(saved | ahead_second | ahead_wait);
assign dbus_addr_held = ahead_wait ? desc[~cp].addr[31:2] : (second | ahead_second) ? c.next_word : c.addr[31:2];
assign held_page0     = desc[0].addr[31:12];
assign held_page1     = desc[1].addr[31:12];
assign held_page_next = c.next_word[29:10];
assign held_is_next   = ~ahead_wait & (second | ahead_second);
assign held_is_1      = cp ^ ahead_wait;
assign dbus_addr  = dbus_direct ? addr[31:2] : dbus_addr_held;
assign dbus_be    = bus_touch ? 4'b0000 : second ? bewin[3:0] : bewin[7:4];
assign dbus_wdata = (state == S_RSP1) ? wwin[31:0] : wwin[63:32];
// A wide request never crosses a cache line or a translation page. The
// cache declines it for uncached accesses; those retain the word fallback.
// An aligned double asks for two words; so does a load whose bytes cross
// into the next word (the cache's read gives the word and the next anyway),
// so that it takes one access, not two. (A store crossing a word still
// writes each word with its own byte enables.)
wire [2:0] bus_last = {1'b0, bus_ea[1:0]} + bus_n - 3'd1;
wire       bus_we   = saved ? c.we : we;
assign dbus_wide = ~second & ~bus_touch & (bus_ea[4:2] != 3'd7) &
                   (bus_nbytes[3] ? (bus_ea[1:0] == 2'd0) : (~bus_we & bus_last[2]));
assign dbus_wdata_next = wwin[31:0];

// ---- load: bytes to register value ------------------------------------------
// (each way's word placed on its own, the tag compare's choice of the way
// last: it was in front of the placement; 75 MHz)
logic [WAYS-1:0][63:0] rwin;
always_comb
	for (int w = 0; w < WAYS; w++)
		rwin[w] = (state == S_RSP1) ? {word0_q, dbus_way_data[w]} :
		          {dbus_way_data[w], dbus_way_next[w]};     // (the next word, wanted or not)
// Decode byte placement when the descriptor is accepted. The returning
// word then traverses one byte selection, without offset shifting followed
// by size masking, reversal and justification muxes on the load-data path.
function automatic logic [3:0][7:0] load_select(
	input logic [1:0] byte_offset, input logic [2:0] byte_count,
	input logic reverse_bytes, input logic left_justified);
	logic [3:0][7:0] selection;
	int source_byte;
	logic use_byte;
	begin
		selection = '0;
		for (int k = 0; k < 4; k++) begin
			source_byte = int'(byte_offset) + k;
			use_byte = (k < int'(byte_count));
			if (reverse_bytes) begin
				source_byte = int'(byte_offset) + 3 - k;
				use_byte = (byte_count == 3'd4) | ((k >= 2) & (3 - k < int'(byte_count)));
			end
			else if (~left_justified & (byte_count == 3'd1)) begin
				source_byte = int'(byte_offset);
				use_byte = (k == 3);
			end
			else if (~left_justified & (byte_count == 3'd2)) begin
				source_byte = int'(byte_offset) + k - 2;
				use_byte = (k >= 2);
			end
			if (use_byte) selection[k] = 8'd1 << source_byte;
		end
		return selection;
	end
endfunction

function automatic logic [63:0] load_place(input logic [63:0] win);
	logic        sign_bit;
	logic [31:0] lword;
	sign_bit = 1'b0;
	for (int j = 0; j < 8; j++) sign_bit |= c.sign_select[j] & win[63 - 8*j];
	lword = '0;
	for (int k = 0; k < 4; k++) begin
		for (int j = 0; j < 8; j++)
			lword[31 - 8*k -: 8] |= {8{c.load_select[k][j]}} & win[63 - 8*j -: 8];
		lword[31 - 8*k -: 8] |= {8{c.load_sext[k] & sign_bit}};
	end
	load_place = dword ? win : {32'd0, lword};
endfunction
logic [WAYS-1:0][63:0] placed;
always_comb begin
	rdata = '0;
	rden  = 1'b0;
	for (int w = 0; w < WAYS; w++) begin
		placed[w] = load_place(rwin[w]);
		rdata |= placed[w] & {64{dbus_way_sel[w]}};
		rden  |= dbus_way_sel[w] & (dbus_way_data[w][30:23] == 8'd0) & (dbus_way_data[w][22:0] != 23'd0);
	end
end
assign rdata_w    = placed;
assign resp_fault = dbus_rvalid & dbus_fault;
assign resp_hit   = dbus_rv_hit  & (dbus_fault | ((state == S_RSP0) & (~two_words | dbus_rwide_hit)) | (state == S_RSP1));
assign resp_miss  = dbus_rv_miss & (dbus_fault | ((state == S_RSP0) & ~two_words) | (state == S_RSP1));
assign resp_valid = dbus_hit ? resp_hit : resp_miss;
/* synthesis translate_off */
always_ff @(posedge clk)
	if (~reset) begin
		if (resp_valid != (dbus_rvalid & (dbus_fault | ((state == S_RSP0) & (~two_words | dbus_rwide)) | (state == S_RSP1))))
			$fatal(1, "the memory unit's answer from its halves differs");
		if (dbus_req_dir & dbus_dir_go & (state != S_REQ0) & ~resp_valid)
			$fatal(1, "a request was granted behind an access that has not answered");
	end
/* synthesis translate_on */

// the request accepted now goes to the descriptor not under way, or to
// cp itself while idle
wire accept = req_valid & ~qv;
wire wi = (state == S_REQ0) ? cp : ~cp;
// the access under way answers for the last time
wire finish = resp_valid;

// The free descriptor (wi, while none waits) takes what is offered in
// every cycle, accepted or not: nothing reads it until it is accepted, and
// the acceptance (behind EX's stall decision) then enables only the state,
// not these hundred-odd registers (2026-10-13, at 105 MHz).
always_ff @(posedge clk) begin
	if (~qv) begin
		desc[wi].we          <= we;
		desc[wi].kind        <= kind;
		desc[wi].addr        <= addr;
		desc[wi].next_word   <= addr[31:2] + 30'd1;
		desc[wi].nbytes      <= nbytes;
		desc[wi].load_select <= load_select(addr[1:0], nbytes[2:0], brev, ljust);
		desc[wi].sign_select <= 8'd1 << addr[1:0];
		desc[wi].load_sext   <= (sext & (nbytes[2:0] == 3'd2) & ~brev & ~ljust) ? 4'b0011 : 4'b0000;
		desc[wi].brev        <= brev;
		desc[wi].ljust       <= ljust;
		desc[wi].win         <= st_window;
		desc[wi].tw          <= (kind == CK_WORD) & (nbytes[3] | 3'({1'b0, addr[1:0]} + nbytes[2:0] - 3'd1) >= 3'd4);
	end
	if (dbus_rvalid & (state == S_RSP0)) word0_q <= dbus_rdata;

	case (state)
		S_REQ0: if (accept) state <= dbus_dir_go ? S_RSP0 : S_HOLD0;
		S_HOLD0: if (dbus_gnt_held) state <= S_RSP0;
		S_RSP0: if (dbus_rvalid & two_words & ~dbus_rwide & ~dbus_fault) state <= S_REQ1;
		S_REQ1: if (dbus_gnt_held) state <= S_RSP1;
		default: ;
	endcase
	if (finish) begin
		// the next access: the one accepted now (on the bus already if the
		// cache took it), or the one waiting
		if (accept) begin
			cp    <= ~cp;
			state <= dbus_dir_go ? S_RSP0 : S_HOLD0;
		end
		else if (qv) begin
			cp    <= ~cp;
			qv    <= 1'b0;
			state <= S_HOLD0;
		end
		else state <= S_REQ0;
	end
	else if (accept & (state != S_REQ0)) qv <= 1'b1;

	if (reset) begin
		state <= S_REQ0;
		qv    <= 1'b0;
	end
end

/* synthesis translate_off */
always_ff @(posedge clk) begin
	if (~reset) begin
		if ((state == S_RSP0) & dbus_sure & two_words & dbus_rvalid & ~dbus_rwide & ~dbus_fault)
			$fatal(1, "a wide access said to be answered wide was not");
		if (dbus_dir_go & ~first_slot) $fatal(1, "a request would be granted with no slot for it");
		if (req_valid & qv) $fatal(1, "a third memory access was offered");
		if ((state != S_REQ0) & (c.tw != two_words_of(c)))   // (one under way: written)
			$fatal(1, "a descriptor's two-word flag differs");
	end
end
/* synthesis translate_on */

endmodule
