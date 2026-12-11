import mda_pkg::*;

// MDA core, Stage A: three-thread barrel pipeline (IF, ID, EX). The instruction and data memories are outside, behind the imem_* and dm_* ports.
// STAGE B: the Stage B units (mda_pins, three mda_engine instances, mda_events) are instantiated here and wired to the EX stage.
// HAS_STAGE_B is forwarded to mda_ex (and from there to mda_wb); with the units in place its default is 1.
// ------------------------------------------------------------------------------
module mda_core #(
    parameter HAS_STAGE_B = 1,
    parameter SAMPLE_COMP = SAMPLE_COMP_DEFAULT,   // STAGE B: engine sample compensation, 0 or 2 cycles
    parameter PIN_INVERT  = PIN_INVERT_DEFAULT     // STAGE B: 1 builds the per-pin output invert
) (
// ------------------------------------------------------------------------------
    // clock and reset
    input  logic         clk,
    input  logic         rst_n,
    // INPUTS:
    input  logic         go,            // one-cycle pulse: load the entry points and release the threads
    input  PcAddr        entry_pc0,
    input  PcAddr        entry_pc1,
    input  PcAddr        entry_pc2,
    input  Instruction   imem_data,     // instruction memory read data (valid the cycle after imem_addr)
    input  Word          dm_rdata,      // data memory read data (valid the cycle after a load)
    input  logic [NUM_PINS-1:0] pad_in, // STAGE B: pad levels, pin n at bit n
    // OUTPUTS:
    // STAGE B: pads
    // ------------------------------------------------------------------------
    output logic [NUM_PINS-1:0] pad_out,    // level driven
    output logic [NUM_PINS-1:0] pad_oe,     // output enable (bidirectional pins)
    output logic [NUM_PINS-1:0] pin_level,  // synchronized pin levels (for the firmware loader)
    // ------------------------------------------------------------------------
    // instruction memory
    output logic         imem_en,
    output PcAddr        imem_addr,
    // data memory
    output logic         dm_en,
    output logic         dm_we,
    output DmemWordAddr  dm_addr,
    output Word          dm_wdata,
    output logic [3:0]   dm_wstrb,
    // trace: one record per instruction in EX, and one per load return
    output logic         tr_valid,
    output Thread        tr_thread,
    output PcAddr        tr_pc,
    output Instruction   tr_instr,
    output logic         tr_rd_we,
    output RegAddr       tr_rd,
    output Word          tr_wdata,
    output Flags         tr_flags,
    output logic         tr_zn_we,
    output logic         tr_z,
    output logic         tr_n,
    output logic         tr_c_we,
    output logic         tr_c,
    output logic         tr_taken,
    output logic         tr_fault,
    output Cause         tr_fault_cause,
    output Word          tr_mem_addr,
    output logic         tr_ld_valid,
    output Thread        tr_ld_thread,
    output RegAddr       tr_ld_rd,
    output Word          tr_ld_data
);

    // run: set by go, cleared by reset
    logic run;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)  run <= 1'b0;
        else if (go) run <= 1'b1;
    end

    // scheduler
    Thread if_thread, id_thread;
    logic  id_v;
    ThreadSel sleep_mask;       // STAGE B: threads asleep in dl, dlrg or waitev

    mda_sched u_sched (
        .clk        (clk),
        .rst_n      (rst_n),
        .run        (run),
        .sleep_mask (sleep_mask), // STAGE B: from mda_events (dl, dlrg, waitev)
        .if_thread  (if_thread),
        .id_thread  (id_thread),
        .id_v       (id_v)
    );

    // EX stage signals (from mda_id_ex), needed by fetch
    logic        ex_v;
    Thread       ex_thread;
    Instruction  ex_instr;
    Word         ex_rs1_data, ex_rs2_data, ex_imm;
    RegAddr      ex_rd_addr;
    logic        ex_reg_write, ex_use_imm, ex_fwd_imm, ex_f_u_alu, ex_illegal;
    logic        ex_br_jof_inv, ex_br_joc_all, ex_mem_byte, ex_sp_valid;
    AluOp        ex_alu_op;
    ResSel       ex_res_sel;
    BrType       ex_br_type;
    MemOp        ex_mem_op;
    SpOp         ex_sp_op;

    // fetch
    PcAddr if_pc, ex_pc;
    logic  pc_in1, pc_in2, pc_cin;
    PcAddr pc_offset;

    mda_fetch u_fetch (
        .clk        (clk),
        .rst_n      (rst_n),
        .go         (go),
        .entry_pc0  (entry_pc0),
        .entry_pc1  (entry_pc1),
        .entry_pc2  (entry_pc2),
        .if_thread  (if_thread),
        .ex_v       (ex_v),
        .ex_thread  (ex_thread),
        .pc_in1     (pc_in1),
        .rs1_pc     (ex_rs1_data[IMEM_ADDR_WIDTH-1:0]),
        .pc_in2     (pc_in2),
        .pc_offset  (pc_offset),
        .pc_cin     (pc_cin),
        .if_pc      (if_pc),
        .ex_pc      (ex_pc)
    );

    assign imem_en   = run;
    assign imem_addr = if_pc;

    // ID stage: the instruction memory output is the IF/ID register
    Instruction id_instr;
    assign id_instr = imem_data;

    ThreadSel id_t;
    assign id_t = {(id_thread == THREAD_2), (id_thread == THREAD_1), (id_thread == THREAD_0)};

    logic       suffix_pend;
    RegAddr     suffix_rd;
    logic [7:0] suffix_imm8;
    logic       lli_first;

    RegAddr rs1_addr, rs2_addr, rd_addr;
    logic   reg_write, use_imm, fwd_imm, f_u_alu, illegal;
    logic   br_jof_inv, br_joc_all, mem_byte, sp_valid;
    AluOp   alu_op;
    ResSel  res_sel;
    ImmSel  imm_sel;
    BrType  br_type;
    MemOp   mem_op;
    SpOp    sp_op;

    mda_decoder u_decoder (
        .instr       (id_instr),
        .suffix_pend (suffix_pend),
        .suffix_rd   (suffix_rd),
        .rs1_addr    (rs1_addr),
        .rs2_addr    (rs2_addr),
        .rd_addr     (rd_addr),
        .reg_write   (reg_write),
        .alu_op      (alu_op),
        .use_imm     (use_imm),
        .fwd_imm     (fwd_imm),
        .res_sel     (res_sel),
        .imm_sel     (imm_sel),
        .f_u_alu     (f_u_alu),
        .illegal     (illegal),
        .br_type     (br_type),
        .br_jof_inv  (br_jof_inv),
        .br_joc_all  (br_joc_all),
        .mem_op      (mem_op),
        .mem_byte    (mem_byte),
        .lli_first   (lli_first),
        .sp_valid    (sp_valid),
        .sp_op       (sp_op)
    );

    mda_suffix u_suffix (
        .clk         (clk),
        .rst_n       (rst_n),
        .id_t        (id_t),
        .id_v        (id_v),
        .lli_first   (lli_first),
        .instr       (id_instr),
        .suffix_pend (suffix_pend),
        .suffix_rd   (suffix_rd),
        .suffix_imm8 (suffix_imm8)
    );

    // register bank: read in ID, written from EX (and the load return)
    Word    id_rs1_data, id_rs2_data, id_imm;
    logic   w_ex_we, w_ld_we;
    Thread  w_ex_thread, w_ld_thread;
    RegAddr w_ex_addr, w_ld_addr;
    Word    w_ex_data, w_ld_data;

    mda_regbank u_regbank (
        .clk         (clk),
        .rd_thread   (id_thread),
        .r_addr1     (rs1_addr),
        .r_addr2     (rs2_addr),
        .w_ex_we     (w_ex_we),
        .w_ex_thread (w_ex_thread),
        .w_ex_addr   (w_ex_addr),
        .w_ex_data   (w_ex_data),
        .w_ld_we     (w_ld_we),
        .w_ld_thread (w_ld_thread),
        .w_ld_addr   (w_ld_addr),
        .w_ld_data   (w_ld_data),
        .r_data1     (id_rs1_data),
        .r_data2     (id_rs2_data)
    );

    mda_imm_gen u_imm_gen (
        .instr       (id_instr),
        .imm_sel     (imm_sel),
        .rs1_data    (id_rs1_data),
        .suffix_imm8 (suffix_imm8),
        .imm_out     (id_imm)
    );

    // ID/EX register
    mda_id_ex u_id_ex (
        .clk           (clk),
        .rst_n         (rst_n),
        .id_v          (id_v),
        .id_thread     (id_thread),
        .id_instr      (id_instr),
        .id_rs1_data   (id_rs1_data),
        .id_rs2_data   (id_rs2_data),
        .id_imm        (id_imm),
        .id_rd_addr    (rd_addr),
        .id_reg_write  (reg_write),
        .id_alu_op     (alu_op),
        .id_use_imm    (use_imm),
        .id_fwd_imm    (fwd_imm),
        .id_res_sel    (res_sel),
        .id_f_u_alu    (f_u_alu),
        .id_illegal    (illegal),
        .id_br_type    (br_type),
        .id_br_jof_inv (br_jof_inv),
        .id_br_joc_all (br_joc_all),
        .id_mem_op     (mem_op),
        .id_mem_byte   (mem_byte),
        .id_sp_valid   (sp_valid),
        .id_sp_op      (sp_op),
        .ex_v          (ex_v),
        .ex_thread     (ex_thread),
        .ex_instr      (ex_instr),
        .ex_rs1_data   (ex_rs1_data),
        .ex_rs2_data   (ex_rs2_data),
        .ex_imm        (ex_imm),
        .ex_rd_addr    (ex_rd_addr),
        .ex_reg_write  (ex_reg_write),
        .ex_alu_op     (ex_alu_op),
        .ex_use_imm    (ex_use_imm),
        .ex_fwd_imm    (ex_fwd_imm),
        .ex_res_sel    (ex_res_sel),
        .ex_f_u_alu    (ex_f_u_alu),
        .ex_illegal    (ex_illegal),
        .ex_br_type    (ex_br_type),
        .ex_br_jof_inv (ex_br_jof_inv),
        .ex_br_joc_all (ex_br_joc_all),
        .ex_mem_op     (ex_mem_op),
        .ex_mem_byte   (ex_mem_byte),
        .ex_sp_valid   (ex_sp_valid),
        .ex_sp_op      (ex_sp_op)
    );

    // STAGE B: signals between the EX stage and the Stage B units
    // ------------------------------------------------------------------------
    Word      rpin_result, push_data, isr_ex;
    logic     pin_cfg_fault, pin_fault, evt_cfg_fault, waitev_fault, ack_err, ack_ovr;
    logic     eng_cfg_fault, eng_launch_fault;
    ThreadSel pe, pin_ovr_set, eng_ovr_set, evt_ovr_set;
    ThreadSel isr_rdy, osr_empty, eng_busy, eng_data_out, eng_clk_out;
    ThreadSel u_msg_n, f_msg_n, u_msg_p, f_msg_p, u_tmr, f_tmr;
    ThreadSel eng_has_din, eng_has_dout, eng_has_cin, eng_has_cout, eng_din_level, eng_cin_level, eng_cin_prev;
    ThreadSel eng_cin_idle, eng_dout_idle, eng_cout_idle, eng_gate_ok;
    Flags     flags_view0, flags_view1, flags_view2;
    // ------------------------------------------------------------------------

    // EX stage
    mda_ex #(
        .HAS_STAGE_B (HAS_STAGE_B)     // STAGE B: forwarded from this module's own parameter
    ) u_ex (
        .clk            (clk),
        .rst_n          (rst_n),
        .ex_v           (ex_v),
        .ex_thread      (ex_thread),
        .ex_instr       (ex_instr),
        .ex_rs1_data    (ex_rs1_data),
        .ex_rs2_data    (ex_rs2_data),
        .ex_imm         (ex_imm),
        .ex_rd_addr     (ex_rd_addr),
        .ex_reg_write   (ex_reg_write),
        .ex_alu_op      (ex_alu_op),
        .ex_use_imm     (ex_use_imm),
        .ex_fwd_imm     (ex_fwd_imm),
        .ex_res_sel     (ex_res_sel),
        .ex_f_u_alu     (ex_f_u_alu),
        .ex_illegal     (ex_illegal),
        .ex_br_type     (ex_br_type),
        .ex_br_jof_inv  (ex_br_jof_inv),
        .ex_br_joc_all  (ex_br_joc_all),
        .ex_mem_op      (ex_mem_op),
        .ex_mem_byte    (ex_mem_byte),
        .ex_sp_valid    (ex_sp_valid),
        .ex_sp_op       (ex_sp_op),             // STAGE B: pull and push borrow the ALU shifter
        .ex_pc          (ex_pc),
        .dm_rdata       (dm_rdata),
        // STAGE B: from the Stage B units (the Stage A ties are gone)
        // ------------------------------------------------------------------
        .sp_isr          (isr_ex),
        .rpin_result     (rpin_result),
        .sp_fault_cfg    (pin_cfg_fault | eng_cfg_fault | evt_cfg_fault),
        .sp_fault_pin    (pin_fault),
        .sp_fault_engine (eng_launch_fault),
        .sp_fault_waitev (waitev_fault),
        .sb_isr_rdy      (isr_rdy),
        .sb_osr_empty    (osr_empty),
        .sb_u_msg_n      (u_msg_n),
        .sb_f_msg_n      (f_msg_n),
        .sb_u_msg_p      (u_msg_p),
        .sb_f_msg_p      (f_msg_p),
        .sb_pe           (pe),
        .sb_u_tmr        (u_tmr),
        .sb_f_tmr        (f_tmr),
        .sb_ovr_set      (pin_ovr_set | eng_ovr_set | evt_ovr_set),
        .sb_ack_err      (ack_err),
        .sb_ack_ovr      (ack_ovr),
        .sp_push_data    (push_data),
        .flags_view0     (flags_view0),
        .flags_view1     (flags_view1),
        .flags_view2     (flags_view2),
        // ------------------------------------------------------------------
        .pc_in1         (pc_in1),
        .pc_in2         (pc_in2),
        .pc_cin         (pc_cin),
        .pc_offset      (pc_offset),
        .dm_en          (dm_en),
        .dm_we          (dm_we),
        .dm_addr        (dm_addr),
        .dm_wdata       (dm_wdata),
        .dm_wstrb       (dm_wstrb),
        .w_ex_we        (w_ex_we),
        .w_ex_thread    (w_ex_thread),
        .w_ex_addr      (w_ex_addr),
        .w_ex_data      (w_ex_data),
        .w_ld_we        (w_ld_we),
        .w_ld_thread    (w_ld_thread),
        .w_ld_addr      (w_ld_addr),
        .w_ld_data      (w_ld_data),
        .tr_flags       (tr_flags),
        .tr_zn_we       (tr_zn_we),
        .tr_z           (tr_z),
        .tr_n           (tr_n),
        .tr_c_we        (tr_c_we),
        .tr_c           (tr_c),
        .tr_taken       (tr_taken),
        .tr_fault       (tr_fault),
        .tr_fault_cause (tr_fault_cause),
        .tr_mem_addr    (tr_mem_addr)
    );

    // STAGE B: pins, shift engines (one per thread) and the timing/event unit
    // ------------------------------------------------------------------------
    mda_pins #(
        .PIN_INVERT (PIN_INVERT)
    ) u_pins (
        .clk           (clk),
        .rst_n         (rst_n),
        .pad_in        (pad_in),
        .ex_v          (ex_v),
        .ex_sp_valid   (ex_sp_valid),
        .ex_sp_op      (ex_sp_op),
        .ex_thread     (ex_thread),
        .ex_instr      (ex_instr),
        .ex_rs1_data   (ex_rs1_data),
        .eng_busy      (eng_busy),
        .eng_data_out  (eng_data_out),
        .eng_clk_out   (eng_clk_out),
        .rpin_result   (rpin_result),
        .cfg_fault     (pin_cfg_fault),
        .pin_fault     (pin_fault),
        .pe            (pe),
        .ovr_set       (pin_ovr_set),
        .pad_out       (pad_out),
        .pad_oe        (pad_oe),
        .pin_level     (pin_level),
        .eng_has_din   (eng_has_din),
        .eng_has_dout  (eng_has_dout),
        .eng_has_cin   (eng_has_cin),
        .eng_has_cout  (eng_has_cout),
        .eng_din_level (eng_din_level),
        .eng_cin_level (eng_cin_level),
        .eng_cin_prev  (eng_cin_prev),
        .eng_cin_idle  (eng_cin_idle),
        .eng_dout_idle (eng_dout_idle),
        .eng_cout_idle (eng_cout_idle),
        .eng_gate_ok   (eng_gate_ok)
    );

    // the three engines (no generate: one explicit instance per thread)
    logic e0_busy, e0_dout, e0_clk, e0_isr_rdy, e0_osr_empty, e0_cfg_fault, e0_launch_fault, e0_ovr;
    logic e1_busy, e1_dout, e1_clk, e1_isr_rdy, e1_osr_empty, e1_cfg_fault, e1_launch_fault, e1_ovr;
    logic e2_busy, e2_dout, e2_clk, e2_isr_rdy, e2_osr_empty, e2_cfg_fault, e2_launch_fault, e2_ovr;
    Word  e0_isr, e1_isr, e2_isr;

    mda_engine #(.THREAD_ID (THREAD_0), .SAMPLE_COMP (SAMPLE_COMP)) u_engine0 (
        .clk (clk), .rst_n (rst_n),
        .ex_v (ex_v), .ex_sp_valid (ex_sp_valid), .ex_sp_op (ex_sp_op), .ex_thread (ex_thread), .ex_instr (ex_instr),
        .ex_rs1_data (ex_rs1_data), .push_data (push_data),
        .has_din (eng_has_din[0]), .has_dout (eng_has_dout[0]), .has_cin (eng_has_cin[0]), .has_cout (eng_has_cout[0]),
        .din_level (eng_din_level[0]), .cin_level (eng_cin_level[0]), .cin_prev (eng_cin_prev[0]), .cin_idle (eng_cin_idle[0]),
        .dout_idle (eng_dout_idle[0]), .cout_idle (eng_cout_idle[0]), .gate_ok (eng_gate_ok[0]),
        .busy (e0_busy), .data_out (e0_dout), .clk_out (e0_clk), .isr (e0_isr), .isr_rdy (e0_isr_rdy), .osr_empty (e0_osr_empty),
        .cfg_fault (e0_cfg_fault), .launch_fault (e0_launch_fault), .ovr_set (e0_ovr)
    );
    mda_engine #(.THREAD_ID (THREAD_1), .SAMPLE_COMP (SAMPLE_COMP)) u_engine1 (
        .clk (clk), .rst_n (rst_n),
        .ex_v (ex_v), .ex_sp_valid (ex_sp_valid), .ex_sp_op (ex_sp_op), .ex_thread (ex_thread), .ex_instr (ex_instr),
        .ex_rs1_data (ex_rs1_data), .push_data (push_data),
        .has_din (eng_has_din[1]), .has_dout (eng_has_dout[1]), .has_cin (eng_has_cin[1]), .has_cout (eng_has_cout[1]),
        .din_level (eng_din_level[1]), .cin_level (eng_cin_level[1]), .cin_prev (eng_cin_prev[1]), .cin_idle (eng_cin_idle[1]),
        .dout_idle (eng_dout_idle[1]), .cout_idle (eng_cout_idle[1]), .gate_ok (eng_gate_ok[1]),
        .busy (e1_busy), .data_out (e1_dout), .clk_out (e1_clk), .isr (e1_isr), .isr_rdy (e1_isr_rdy), .osr_empty (e1_osr_empty),
        .cfg_fault (e1_cfg_fault), .launch_fault (e1_launch_fault), .ovr_set (e1_ovr)
    );
    mda_engine #(.THREAD_ID (THREAD_2), .SAMPLE_COMP (SAMPLE_COMP)) u_engine2 (
        .clk (clk), .rst_n (rst_n),
        .ex_v (ex_v), .ex_sp_valid (ex_sp_valid), .ex_sp_op (ex_sp_op), .ex_thread (ex_thread), .ex_instr (ex_instr),
        .ex_rs1_data (ex_rs1_data), .push_data (push_data),
        .has_din (eng_has_din[2]), .has_dout (eng_has_dout[2]), .has_cin (eng_has_cin[2]), .has_cout (eng_has_cout[2]),
        .din_level (eng_din_level[2]), .cin_level (eng_cin_level[2]), .cin_prev (eng_cin_prev[2]), .cin_idle (eng_cin_idle[2]),
        .dout_idle (eng_dout_idle[2]), .cout_idle (eng_cout_idle[2]), .gate_ok (eng_gate_ok[2]),
        .busy (e2_busy), .data_out (e2_dout), .clk_out (e2_clk), .isr (e2_isr), .isr_rdy (e2_isr_rdy), .osr_empty (e2_osr_empty),
        .cfg_fault (e2_cfg_fault), .launch_fault (e2_launch_fault), .ovr_set (e2_ovr)
    );

    assign eng_busy         = {e2_busy, e1_busy, e0_busy};
    assign eng_data_out     = {e2_dout, e1_dout, e0_dout};
    assign eng_clk_out      = {e2_clk, e1_clk, e0_clk};
    assign isr_rdy          = {e2_isr_rdy, e1_isr_rdy, e0_isr_rdy};
    assign osr_empty        = {e2_osr_empty, e1_osr_empty, e0_osr_empty};
    assign eng_ovr_set      = {e2_ovr, e1_ovr, e0_ovr};
    assign eng_cfg_fault    = e0_cfg_fault | e1_cfg_fault | e2_cfg_fault;           // only the engine of the thread in EX can fault
    assign eng_launch_fault = e0_launch_fault | e1_launch_fault | e2_launch_fault;

    // ISR of the thread in EX, for pull
    always_comb begin
        case (ex_thread)
            THREAD_1: isr_ex = e1_isr;
            THREAD_2: isr_ex = e2_isr;
            default:  isr_ex = e0_isr;
        endcase
    end

    mda_events u_events (
        .clk          (clk),
        .rst_n        (rst_n),
        .ex_v         (ex_v),
        .ex_sp_valid  (ex_sp_valid),
        .ex_sp_op     (ex_sp_op),
        .ex_thread    (ex_thread),
        .ex_instr     (ex_instr),
        .ex_rs1_data  (ex_rs1_data),
        .view0        (flags_view0),
        .view1        (flags_view1),
        .view2        (flags_view2),
        .sleep_mask   (sleep_mask),
        .u_msg_n      (u_msg_n),
        .f_msg_n      (f_msg_n),
        .u_msg_p      (u_msg_p),
        .f_msg_p      (f_msg_p),
        .u_tmr        (u_tmr),
        .f_tmr        (f_tmr),
        .ovr_set      (evt_ovr_set),
        .ack_err      (ack_err),
        .ack_ovr      (ack_ovr),
        .cfg_fault    (evt_cfg_fault),
        .waitev_fault (waitev_fault)
    );
    // ------------------------------------------------------------------------

    // trace
    assign tr_valid     = ex_v;
    assign tr_thread    = ex_thread;
    assign tr_pc        = ex_pc;
    assign tr_instr     = ex_instr;
    assign tr_rd_we     = w_ex_we;
    assign tr_rd        = w_ex_addr;
    assign tr_wdata     = w_ex_data;
    assign tr_ld_valid  = w_ld_we;
    assign tr_ld_thread = w_ld_thread;
    assign tr_ld_rd     = w_ld_addr;
    assign tr_ld_data   = w_ld_data;

endmodule
