import mda_pkg::*;
import mda_isa_pkg::*;

// EX stage: ALU, jump control, load/store, fault collection, write-back and the three per-thread flag registers. Only the thread in EX is active.
// STAGE B: HAS_STAGE_B is forwarded to mda_wb, which masks the Stage B register write while it is 0 (Stage A behavior).
// The Stage B units exist now, so the default is 1.
// ------------------------------------------------------------------------------
module mda_ex #(
    parameter HAS_STAGE_B = 1
) (
// ------------------------------------------------------------------------------
    // clock and reset
    input  logic        clk,
    input  logic        rst_n,
    // INPUTS (from mda_id_ex):
    input  logic        ex_v,
    input  Thread       ex_thread,
    input  Instruction  ex_instr,
    input  Word         ex_rs1_data,
    input  Word         ex_rs2_data,
    input  Word         ex_imm,
    input  RegAddr      ex_rd_addr,
    input  logic        ex_reg_write,
    input  AluOp        ex_alu_op,
    input  logic        ex_use_imm,
    input  logic        ex_fwd_imm,
    input  ResSel       ex_res_sel,
    input  logic        ex_f_u_alu,
    input  logic        ex_illegal,
    input  BrType       ex_br_type,
    input  logic        ex_br_jof_inv,
    input  logic        ex_br_joc_all,
    input  MemOp        ex_mem_op,
    input  logic        ex_mem_byte,
    input  logic        ex_sp_valid,
    input  SpOp         ex_sp_op,       // STAGE B: which Stage B instruction (pull and push borrow the ALU shifter)
    // from mda_fetch and the data memory
    input  PcAddr       ex_pc,          // PC of the thread in EX
    input  Word         dm_rdata,       // data memory read data
    // STAGE B: inputs from the Stage B units (mda_pins, mda_engine, mda_events)
    // ------------------------------------------------------------------------
    input  Word         sp_isr,          // ISR of the thread in EX, shifted by the ALU for pull
    input  Word         rpin_result,     // result of rpin
    input  logic        sp_fault_cfg,    // bad cfg (cause 010)
    input  logic        sp_fault_pin,    // bad rpin/wpin pin access (cause 011)
    input  logic        sp_fault_engine, // bad engine launch (cause 100)
    input  logic        sp_fault_waitev, // bad waitev mask (cause 101)
    input  ThreadSel    sb_isr_rdy,      // shift-engine ISR ready, one bit per thread
    input  ThreadSel    sb_osr_empty,    // shift-engine OSR empty, one bit per thread
    input  ThreadSel    sb_u_msg_n,      // doorbell MSG_N update strobe, one bit per thread
    input  ThreadSel    sb_f_msg_n,      // doorbell MSG_N value, one bit per thread
    input  ThreadSel    sb_u_msg_p,      // doorbell MSG_P update strobe, one bit per thread
    input  ThreadSel    sb_f_msg_p,      // doorbell MSG_P value, one bit per thread
    input  ThreadSel    sb_pe,           // pin event (LIVE), one bit per thread
    input  ThreadSel    sb_u_tmr,        // TMR complete update strobe, one bit per thread
    input  ThreadSel    sb_f_tmr,        // TMR complete value, one bit per thread
    input  ThreadSel    sb_ovr_set,      // OVR set by a Stage B unit (lost pin event, push/inp overrun, doorbell overrun), per thread
    input  logic        sb_ack_err,      // flg: clear ERR and its cause in the thread in EX
    input  logic        sb_ack_ovr,      // flg: clear OVR in the thread in EX
    // ------------------------------------------------------------------------
    // OUTPUTS:
    // to mda_fetch
    output logic        pc_in1,
    output logic        pc_in2,
    output logic        pc_cin,
    output PcAddr       pc_offset,
    // to the data memory
    output logic        dm_en,
    output logic        dm_we,
    output DmemWordAddr dm_addr,
    output Word         dm_wdata,
    output logic [3:0]  dm_wstrb,
    // to mda_regbank
    output logic        w_ex_we,
    output Thread       w_ex_thread,
    output RegAddr      w_ex_addr,
    output Word         w_ex_data,
    output logic        w_ld_we,
    output Thread       w_ld_thread,
    output RegAddr      w_ld_addr,
    output Word         w_ld_data,
    // STAGE B: to the Stage B units
    // ------------------------------------------------------------------------
    output Word         sp_push_data,   // rs1 shifted by the push amount, for the OSR
    output Flags        flags_view0,    // flags of each thread as seen in this cycle (waitev, doorbell overrun)
    output Flags        flags_view1,
    output Flags        flags_view2,
    // ------------------------------------------------------------------------
    // trace
    output Flags        tr_flags,       // flags of the thread in EX, as seen by this instruction
    output logic        tr_zn_we,       // this instruction updates Z and N
    output logic        tr_z,
    output logic        tr_n,
    output logic        tr_c_we,        // this instruction updates C
    output logic        tr_c,
    output logic        tr_taken,       // the jump is taken
    output logic        tr_fault,       // a fault in this instruction
    output Cause        tr_fault_cause,
    output Word         tr_mem_addr     // effective address (the ALU result)
);

    // ALU
    Word  alu_result;
    logic alu_zero, alu_neg, alu_carry, alu_carry_upd;

    // STAGE B: pull and push use the ALU shifter: pull shifts the ISR right, push shifts rs1 left (for the OSR). The shift
    // amount is the 5-bit field of the instruction. The decoder leaves both as forwarded zero immediates without flag updates.
    // ------------------------------------------------------------------------
    logic sp_pull_op, sp_push_op;
    Word  alu_rs1, alu_imm;
    AluOp alu_op_eff;
    logic alu_use_imm, alu_fwd_imm;
    assign sp_pull_op = ex_sp_valid & (ex_sp_op == SP_PULL);
    assign sp_push_op = ex_sp_valid & (ex_sp_op == SP_PUSH);
    always_comb begin
        alu_rs1     = ex_rs1_data;
        alu_imm     = ex_imm;
        alu_op_eff  = ex_alu_op;
        alu_use_imm = ex_use_imm;
        alu_fwd_imm = ex_fwd_imm;
        if (sp_pull_op) begin
            alu_rs1     = sp_isr;
            alu_imm     = {{(DATA_WIDTH-5){1'b0}}, ex_instr[9:5]};
            alu_op_eff  = ALU_SHR;
            alu_use_imm = 1'b1;
            alu_fwd_imm = 1'b0;
        end else if (sp_push_op) begin
            alu_imm     = {{(DATA_WIDTH-5){1'b0}}, ex_instr[13], ex_instr[9:6]};
            alu_op_eff  = ALU_SHL;
            alu_use_imm = 1'b1;
            alu_fwd_imm = 1'b0;
        end
    end
    // ------------------------------------------------------------------------

    // STAGE B: loads and stores get their own address adder (rs1 + imm). They used to take the address from alu_result, which
    // now sits behind the pull/push operand mux, the op decode and the result mux. That made address -> fault check -> dm_en
    // the critical path at 60 MHz. Loads and stores are never pull/push, and the decoder always gives them ADD with an
    // immediate, so the value is the same as alu_result for every memory access.
    // ------------------------------------------------------------------------
    Word lsu_addr;
    assign lsu_addr = ex_rs1_data + ex_imm;
    // ------------------------------------------------------------------------
    mda_alu u_alu (
        .alu_op        (alu_op_eff),        // STAGE B: was ex_alu_op
        .rs1_data      (alu_rs1),           // STAGE B: was ex_rs1_data
        .rs2_data      (ex_rs2_data),
        .use_imm       (alu_use_imm),       // STAGE B: was ex_use_imm
        .imm           (alu_imm),           // STAGE B: was ex_imm
        .fwd_imm       (alu_fwd_imm),       // STAGE B: was ex_fwd_imm
        .result        (alu_result),
        .alu_zero      (alu_zero),
        .alu_neg       (alu_neg),
        .alu_carry     (alu_carry),
        .alu_carry_upd (alu_carry_upd)
    );

    // jump control
    logic  taken;
    PcAddr link;
    Flags  flags_ex;

    mda_branch_unit u_branch (
        .ex_v       (ex_v),
        .br_type    (ex_br_type),
        .br_jof_inv (ex_br_jof_inv),
        .br_joc_all (ex_br_joc_all),
        .instr      (ex_instr),
        .flags      (flags_ex),
        .rs1_data   (ex_rs1_data),
        .ex_pc      (ex_pc),
        .taken      (taken),
        .pc_in1     (pc_in1),
        .pc_in2     (pc_in2),
        .pc_cin     (pc_cin),
        .pc_offset  (pc_offset),
        .link       (link)
    );

    // load/store
    logic lsu_fault, lsu_fault_type;
    logic ld_valid;
    RegAddr ld_rd;
    Thread  ld_thread;
    Word    ld_data;

    mda_lsu u_lsu (
        .clk            (clk),
        .rst_n          (rst_n),
        .ex_v           (ex_v),
        .mem_op         (ex_mem_op),
        .mem_byte       (ex_mem_byte),
        .addr           (lsu_addr),         // STAGE B: was alu_result
        .store_data     (ex_rs2_data),
        .rd_addr        (ex_rd_addr),
        .ex_thread      (ex_thread),
        .dm_rdata       (dm_rdata),
        .dm_en          (dm_en),
        .dm_we          (dm_we),
        .dm_addr        (dm_addr),
        .dm_wdata       (dm_wdata),
        .dm_wstrb       (dm_wstrb),
        .fault          (lsu_fault),
        .lsu_fault_type (lsu_fault_type),
        .ld_valid       (ld_valid),
        .ld_rd          (ld_rd),
        .ld_thread      (ld_thread),
        .ld_data        (ld_data)
    );

    // faults
    logic u_err, f_err, u_ovr, f_ovr;
    Cause f_errc;
    logic err_now;
    assign err_now = flags_ex[FLAG_ERR];

    mda_fault u_fault (
        .ex_v            (ex_v),
        .illegal         (ex_illegal),
        .lsu_fault       (lsu_fault),
        .lsu_fault_type  (lsu_fault_type),
        // STAGE B: the four new fault sources, passed straight through from this module's own inputs
        .sp_fault_cfg    (sp_fault_cfg),
        .sp_fault_pin    (sp_fault_pin),
        .sp_fault_engine (sp_fault_engine),
        .sp_fault_waitev (sp_fault_waitev),
        .err_now         (err_now),
        .u_err           (u_err),
        .f_err           (f_err),
        .f_errc          (f_errc),
        .u_ovr           (u_ovr),
        .f_ovr           (f_ovr)
    );

    // write-back
    mda_wb #(
        .HAS_STAGE_B (HAS_STAGE_B)     // STAGE B: forwarded from this module's own parameter
    ) u_wb (
        .ex_v        (ex_v),
        .ex_thread   (ex_thread),
        .reg_write   (ex_reg_write),
        .sp_valid    (ex_sp_valid),
        .rd_addr     (ex_rd_addr),
        .res_sel     (ex_res_sel),
        .alu_result  (alu_result),
        .link        (link),
        .sp_result   (sp_pull_op ? alu_result : rpin_result),     // STAGE B: was tied to 32'd0; the shifted ISR for pull, else rpin
        .ld_valid    (ld_valid),
        .ld_rd       (ld_rd),
        .ld_thread   (ld_thread),
        .ld_data     (ld_data),
        .w_ex_we     (w_ex_we),
        .w_ex_addr   (w_ex_addr),
        .w_ex_thread (w_ex_thread),
        .w_ex_data   (w_ex_data),
        .w_ld_we     (w_ld_we),
        .w_ld_addr   (w_ld_addr),
        .w_ld_thread (w_ld_thread),
        .w_ld_data   (w_ld_data)
    );

    // per-thread flags: only the register of the thread in EX is updated
    logic u_alu_ex, u_carry_ex;
    logic sel0, sel1, sel2;
    Flags flags0, flags1, flags2;

    assign u_alu_ex   = ex_v & ex_f_u_alu;
    assign u_carry_ex = u_alu_ex & alu_carry_upd;
    assign sel0 = (ex_thread == THREAD_0);
    assign sel1 = (ex_thread == THREAD_1);
    assign sel2 = (ex_thread == THREAD_2);

    mda_flags u_flags0 (
        .clk         (clk),
        .rst_n       (rst_n),
        .u_alu       (u_alu_ex & sel0),
        .f_alu_zero  (alu_zero),
        .f_alu_neg   (alu_neg),
        .f_alu_carry (alu_carry),
        .u_alu_carry (u_carry_ex & sel0),
        .u_err       ((u_err | sb_ack_err) & sel0),     // STAGE B: flg acknowledges ERR (was u_err & sel0)
        .f_err       (u_err),                          // STAGE B: 1 for a fault, 0 for an acknowledge (was f_err, always 1)
        .f_errc      (f_errc),
        // STAGE B: thread 0's bit of each per-thread engine/doorbell/pin/timer signal (was tied to the Stage A defaults)
        .f_isr_rdy   (sb_isr_rdy[0]),
        .f_osr_empty (sb_osr_empty[0]),
        .u_msg_n     (sb_u_msg_n[0]),
        .f_msg_n     (sb_f_msg_n[0]),
        .u_msg_p     (sb_u_msg_p[0]),
        .f_msg_p     (sb_f_msg_p[0]),
        .f_pe        (sb_pe[0]),
        .u_ovr       (((u_ovr | sb_ack_ovr) & sel0) | sb_ovr_set[0]),     // STAGE B: Stage B overruns set, flg clears (was u_ovr & sel0)
        .f_ovr       ((u_ovr & sel0) | sb_ovr_set[0]),                     // STAGE B: a set wins over the acknowledge (was f_ovr)
        .u_tmr       (sb_u_tmr[0]),
        .f_tmr       (sb_f_tmr[0]),
        .flags_out   (flags0)
    );

    mda_flags u_flags1 (
        .clk         (clk),
        .rst_n       (rst_n),
        .u_alu       (u_alu_ex & sel1),
        .f_alu_zero  (alu_zero),
        .f_alu_neg   (alu_neg),
        .f_alu_carry (alu_carry),
        .u_alu_carry (u_carry_ex & sel1),
        .u_err       ((u_err | sb_ack_err) & sel1),     // STAGE B: flg acknowledges ERR (was u_err & sel1)
        .f_err       (u_err),                          // STAGE B: 1 for a fault, 0 for an acknowledge (was f_err, always 1)
        .f_errc      (f_errc),
        // STAGE B: thread 1's bit of each per-thread engine/doorbell/pin/timer signal (was tied to the Stage A defaults)
        .f_isr_rdy   (sb_isr_rdy[1]),
        .f_osr_empty (sb_osr_empty[1]),
        .u_msg_n     (sb_u_msg_n[1]),
        .f_msg_n     (sb_f_msg_n[1]),
        .u_msg_p     (sb_u_msg_p[1]),
        .f_msg_p     (sb_f_msg_p[1]),
        .f_pe        (sb_pe[1]),
        .u_ovr       (((u_ovr | sb_ack_ovr) & sel1) | sb_ovr_set[1]),     // STAGE B: Stage B overruns set, flg clears (was u_ovr & sel1)
        .f_ovr       ((u_ovr & sel1) | sb_ovr_set[1]),                     // STAGE B: a set wins over the acknowledge (was f_ovr)
        .u_tmr       (sb_u_tmr[1]),
        .f_tmr       (sb_f_tmr[1]),
        .flags_out   (flags1)
    );

    mda_flags u_flags2 (
        .clk         (clk),
        .rst_n       (rst_n),
        .u_alu       (u_alu_ex & sel2),
        .f_alu_zero  (alu_zero),
        .f_alu_neg   (alu_neg),
        .f_alu_carry (alu_carry),
        .u_alu_carry (u_carry_ex & sel2),
        .u_err       ((u_err | sb_ack_err) & sel2),     // STAGE B: flg acknowledges ERR (was u_err & sel2)
        .f_err       (u_err),                          // STAGE B: 1 for a fault, 0 for an acknowledge (was f_err, always 1)
        .f_errc      (f_errc),
        // STAGE B: thread 2's bit of each per-thread engine/doorbell/pin/timer signal (was tied to the Stage A defaults)
        .f_isr_rdy   (sb_isr_rdy[2]),
        .f_osr_empty (sb_osr_empty[2]),
        .u_msg_n     (sb_u_msg_n[2]),
        .f_msg_n     (sb_f_msg_n[2]),
        .u_msg_p     (sb_u_msg_p[2]),
        .f_msg_p     (sb_f_msg_p[2]),
        .f_pe        (sb_pe[2]),
        .u_ovr       (((u_ovr | sb_ack_ovr) & sel2) | sb_ovr_set[2]),     // STAGE B: Stage B overruns set, flg clears (was u_ovr & sel2)
        .f_ovr       ((u_ovr & sel2) | sb_ovr_set[2]),                     // STAGE B: a set wins over the acknowledge (was f_ovr)
        .u_tmr       (sb_u_tmr[2]),
        .f_tmr       (sb_f_tmr[2]),
        .flags_out   (flags2)
    );

    // flags of the thread in EX (thread 3 is unused and reads thread 0)
    always_comb begin
        case (ex_thread)
            THREAD_1: flags_ex = flags1;
            THREAD_2: flags_ex = flags2;
            default:  flags_ex = flags0;
        endcase
    end

    assign tr_flags       = flags_ex;
    // STAGE B: flag views of the three threads (for mda_events), and the shifted rs1 of push (for the OSR)
    // ------------------------------------------------------------------------
    assign flags_view0    = flags0;
    assign flags_view1    = flags1;
    assign flags_view2    = flags2;
    assign sp_push_data   = alu_result;
    // ------------------------------------------------------------------------
    assign tr_zn_we       = u_alu_ex;
    assign tr_z           = alu_zero;
    assign tr_n           = alu_neg;
    assign tr_c_we        = u_carry_ex;
    assign tr_c           = alu_carry;
    assign tr_taken       = taken;
    // STAGE B: added the four new fault sources (sp_fault_cfg/pin/engine/waitev)
    assign tr_fault       = ex_v & (lsu_fault | ex_illegal | sp_fault_cfg | sp_fault_pin | sp_fault_engine | sp_fault_waitev);
    assign tr_fault_cause = f_errc;
    assign tr_mem_addr    = alu_result;

endmodule
