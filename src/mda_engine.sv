import mda_pkg::*;
import mda_isa_pkg::*;

// STAGE B
// Shift engine of one thread, with its ISR and OSR: pull, push, inp, outp and cfg #ENG_DIV, #ENG_CTL, #ENG_ABORT.
// One instance per thread. The pacing (divider, clock output or clock input) is chosen at launch from the thread's pin roles.
module mda_engine #(
    parameter Thread THREAD_ID   = THREAD_0,            // the thread that owns this engine
    parameter        SAMPLE_COMP = SAMPLE_COMP_DEFAULT  // 0 or 2: delay of the sample strobes and the completion in the divider-paced modes
) (
    // clock and reset
    input  logic        clk,
    input  logic        rst_n,
    // INPUTS:
    // EX stage
    input  logic        ex_v,
    input  logic        ex_sp_valid,
    input  SpOp         ex_sp_op,
    input  Thread       ex_thread,
    input  Instruction  ex_instr,
    input  Word         ex_rs1_data,
    input  Word         push_data,      // rs1 shifted left by the push amount (from the ALU shifter)
    // pin roles of this thread (from mda_pins)
    input  logic        has_din,
    input  logic        has_dout,
    input  logic        has_cin,
    input  logic        has_cout,
    input  logic        din_level,
    input  logic        cin_level,
    input  logic        cin_prev,
    input  logic        cin_idle,       // clock polarity of a slave
    input  logic        dout_idle,
    input  logic        cout_idle,      // clock polarity of a master
    input  logic        gate_ok,        // the gate is asserted, or there is no gate pin
    // OUTPUTS:
    output logic        busy,           // a transfer is running (low in the cycle it completes)
    output logic        data_out,       // level for the engine data pins
    output logic        clk_out,        // level for the engine clock pins
    output Word         isr,            // input shift register (read by pull through the ALU shifter)
    output logic        isr_rdy,        // ISR_RDY flag
    output logic        osr_empty,      // OSR_EMPTY flag
    output logic        cfg_fault,      // bad cfg #ENG_DIV or #ENG_CTL (cause 010)
    output logic        launch_fault,   // bad inp or outp (cause 100)
    output logic        ovr_set         // OVR for this thread: push over a full OSR, or inp over an unread ISR
);

    //--------------------------------------------------------------------------
    // State
    //--------------------------------------------------------------------------
    logic [15:0] div_q;                 // ENG_DIV
    logic        msb_q, duplex_q, cpha_q;   // ENG_CTL
    logic        busy_q;
    EngMode      mode_q;
    logic        rx_q, tx_q;            // this transfer shifts in, shifts out
    logic [4:0]  nm1_q;                 // bit count minus 1
    logic [4:0]  idx_q;                 // bits completed
    logic [15:0] cnt_q;                 // cycles to the next boundary of a divider-paced transfer
    logic        half_q;                // clock-out mode: the next boundary ends the second half of the bit
    logic        ended_q;               // divider-paced: the last boundary has passed, the completion is in the pipe
    logic        done_pend_q;           // slave: the last trailing edge has passed, the completion is in the next cycle
    logic        pol_q;                 // clock-out mode: idle level of the clock, latched at launch
    logic [2:0]  samp_pipe;             // sample strobes of the divider-paced modes, delayed by SAMPLE_COMP + 1 cycles
    logic [2:0]  last_pipe;             // the last boundary, delayed the same way (the completion)
    logic        dout_q, clk_q;
    Word         isr_q, osr_q;
    logic        isr_rdy_q, osr_empty_q;

    //--------------------------------------------------------------------------
    // EX decode
    //--------------------------------------------------------------------------
    logic     mine, op_pull, op_push, op_inp, op_outp, op_cfg;
    logic     cfg_div, cfg_ctl, cfg_abort;
    CfgTarget cfg_target;
    assign mine       = ex_v & ex_sp_valid & (ex_thread == THREAD_ID);
    assign op_pull    = mine & (ex_sp_op == SP_PULL);
    assign op_push    = mine & (ex_sp_op == SP_PUSH);
    assign op_inp     = mine & (ex_sp_op == SP_INP);
    assign op_outp    = mine & (ex_sp_op == SP_OUTP);
    assign op_cfg     = mine & (ex_sp_op == SP_CFG);
    assign cfg_target = ex_instr[8:6];
    assign cfg_div    = op_cfg & (cfg_target == CFG_TGT_ENG_DIV);
    assign cfg_ctl    = op_cfg & (cfg_target == CFG_TGT_ENG_CTL);
    assign cfg_abort  = op_cfg & (cfg_target == CFG_TGT_ENG_ABORT);

    //--------------------------------------------------------------------------
    // Completion and busy. The completion strobe ends the transfer in its own cycle, so a launch or a cfg in that cycle
    // already sees the engine idle.
    //--------------------------------------------------------------------------
    logic sample_master, done_master, done_now;
    assign sample_master = (SAMPLE_COMP == 2) ? samp_pipe[2] : samp_pipe[0];
    assign done_master   = (SAMPLE_COMP == 2) ? last_pipe[2] : last_pipe[0];
    assign done_now      = busy_q & ((mode_q == ENG_MODE_SLAVE) ? done_pend_q : done_master);
    assign busy          = busy_q & ~done_now;

    //--------------------------------------------------------------------------
    // Launch and cfg checks
    //--------------------------------------------------------------------------
    logic   launch, rx_new, tx_new, div_fault, ctl_fault;
    EngMode mode_new;
    assign launch_fault = (op_inp | op_outp) & (busy | ~(has_din | has_dout));
    assign launch       = (op_inp | op_outp) & ~launch_fault;
    assign rx_new       = op_inp | duplex_q;            // a duplex transfer shifts both registers
    assign tx_new       = op_outp | duplex_q;
    assign mode_new     = has_cin ? ENG_MODE_SLAVE : (has_cout ? ENG_MODE_CLOCK_OUT : ENG_MODE_DIVIDER);
    assign div_fault    = cfg_div & (busy | (ex_rs1_data[15:0] == 16'd0) | (|ex_rs1_data[DATA_WIDTH-1:16]));
    // ENG_CTL bits [6:3] (continuous mode, line coding) stay reserved until their hardware exists
    assign ctl_fault    = cfg_ctl & (busy | (|ex_rs1_data[DATA_WIDTH-1:3]));
    assign cfg_fault    = div_fault | ctl_fault;

    //--------------------------------------------------------------------------
    // Bit timing
    //--------------------------------------------------------------------------
    // divider-paced modes: a boundary every DIV cycles (the strobe is in the cycle before it). In clock-out mode the boundaries
    // alternate between the leading clock edge and the trailing one, and only the trailing one ends a bit.
    logic master_run, bnd, bnd_lead, bnd_adv, bnd_sample;
    assign master_run = busy_q & (mode_q != ENG_MODE_SLAVE) & ~ended_q;
    assign bnd        = master_run & (cnt_q == 16'd1);
    assign bnd_lead   = bnd & (mode_q == ENG_MODE_CLOCK_OUT) & ~half_q;
    assign bnd_adv    = bnd & ((mode_q == ENG_MODE_DIVIDER) | half_q);
    // phase 0 samples on the leading edge, phase 1 on the trailing one. The divider mode samples at every boundary.
    assign bnd_sample = rx_q & (((mode_q == ENG_MODE_DIVIDER) & bnd) | (bnd_lead & ~cpha_q) | (bnd_adv & (mode_q == ENG_MODE_CLOCK_OUT) & cpha_q));

    // slave mode: paced by the edges of the clock-in pin, while the gate is asserted (A7: a deasserted gate stops the edges)
    logic slave_run, cin_edge, slave_lead, slave_trail, slave_sample;
    assign slave_run    = busy_q & (mode_q == ENG_MODE_SLAVE) & ~done_pend_q & gate_ok;
    assign cin_edge     = slave_run & (cin_level != cin_prev);
    assign slave_lead   = cin_edge & (cin_level != cin_idle);
    assign slave_trail  = cin_edge & (cin_level == cin_idle);
    assign slave_sample = rx_q & (cpha_q ? slave_trail : slave_lead);

    // events of this cycle
    logic adv, last, lead_load, sample_now, sample_bit;
    assign adv        = bnd_adv | slave_trail;                          // a bit ends: the OSR shifts
    assign last       = adv & (idx_q == nm1_q);
    assign lead_load  = cpha_q & tx_q & (bnd_lead | slave_lead);        // phase 1: the bit is driven on the leading edge
    assign sample_now = busy_q & ((mode_q == ENG_MODE_SLAVE) ? slave_sample : sample_master);
    assign sample_bit = has_din ? din_level : 1'b1;                     // no data-in pin reads as 1

    logic first_bit, next_bit;
    assign first_bit = msb_q ? osr_q[DATA_WIDTH-1] : osr_q[0];          // bit to drive now
    assign next_bit  = msb_q ? osr_q[DATA_WIDTH-2] : osr_q[1];          // bit after the next shift

    //--------------------------------------------------------------------------
    // Control state
    //--------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            div_q       <= 16'd1;
            msb_q       <= 1'b0;
            duplex_q    <= 1'b0;
            cpha_q      <= 1'b0;
            busy_q      <= 1'b0;
            mode_q      <= ENG_MODE_DIVIDER;
            rx_q        <= 1'b0;
            tx_q        <= 1'b0;
            nm1_q       <= 5'd0;
            idx_q       <= 5'd0;
            cnt_q       <= 16'd1;
            half_q      <= 1'b0;
            ended_q     <= 1'b0;
            done_pend_q <= 1'b0;
            pol_q       <= 1'b0;
            samp_pipe   <= 3'd0;
            last_pipe   <= 3'd0;
            dout_q      <= 1'b0;
            clk_q       <= 1'b0;
            isr_rdy_q   <= 1'b0;
            osr_empty_q <= 1'b1;
        end else begin
            // configuration (only while idle, a faulting cfg has no effect)
            if (cfg_div && !div_fault) div_q <= ex_rs1_data[15:0];
            if (cfg_ctl && !ctl_fault) begin
                msb_q    <= ex_rs1_data[ENGCTL_MSB_FIRST];
                duplex_q <= ex_rs1_data[ENGCTL_DUPLEX];
                cpha_q   <= ex_rs1_data[ENGCTL_CPHA];
            end

            // the strobe pipes always shift, and are cleared by a launch or an abort below
            samp_pipe <= {samp_pipe[1:0], bnd_sample};
            last_pipe <= {last_pipe[1:0], bnd & bnd_adv & (idx_q == nm1_q)};

            if (launch) begin
                busy_q      <= 1'b1;
                mode_q      <= mode_new;
                rx_q        <= rx_new;
                tx_q        <= tx_new;
                nm1_q       <= ex_instr[10:6];
                idx_q       <= 5'd0;
                cnt_q       <= div_q;
                half_q      <= 1'b0;
                ended_q     <= 1'b0;
                done_pend_q <= 1'b0;
                pol_q       <= cout_idle;
                samp_pipe   <= 3'd0;
                last_pipe   <= 3'd0;
                clk_q       <= cout_idle;
                // the first bit is ready at the launch, except in phase 1 with a clock, where it follows the first leading edge
                if (tx_new && !(cpha_q && (mode_new != ENG_MODE_DIVIDER))) dout_q <= first_bit;
                else                                                        dout_q <= dout_idle;
            end else if (cfg_abort) begin
                busy_q      <= 1'b0;
                ended_q     <= 1'b0;
                done_pend_q <= 1'b0;
                samp_pipe   <= 3'd0;
                last_pipe   <= 3'd0;
            end else begin
                if (done_now) busy_q <= 1'b0;
                if (master_run) begin
                    cnt_q <= bnd ? div_q : (cnt_q - 16'd1);
                    if (bnd && (mode_q == ENG_MODE_CLOCK_OUT)) half_q <= ~half_q;
                    if (bnd_lead)              clk_q <= ~pol_q;
                    if (bnd_adv && (mode_q == ENG_MODE_CLOCK_OUT)) clk_q <= pol_q;
                    if (bnd && last)           ended_q <= 1'b1;
                end
                if (slave_trail && last) done_pend_q <= 1'b1;
                if (adv) idx_q <= idx_q + 5'd1;
                // data out: phase 0 drives the next bit when a bit ends (except after the last one), phase 1 on the leading edge
                if (adv && tx_q && !last && !(cpha_q && (mode_q != ENG_MODE_DIVIDER))) dout_q <= next_bit;
                else if (lead_load)                                                   dout_q <= first_bit;
            end

            // flags: a completion sets, the instruction that consumes or restarts clears, and the set wins
            isr_rdy_q   <= (done_now & rx_q) | (isr_rdy_q & ~(op_pull | (launch & rx_new)));
            osr_empty_q <= (done_now & tx_q) | cfg_abort | (osr_empty_q & ~op_push);
        end
    end

    //--------------------------------------------------------------------------
    // ISR and OSR (payload, not reset)
    //--------------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (launch && rx_new)  isr_q <= '0;
        else if (sample_now)   isr_q <= msb_q ? {isr_q[DATA_WIDTH-2:0], sample_bit} : {sample_bit, isr_q[DATA_WIDTH-1:1]};
        if (op_push)                         osr_q <= push_data;
        else if (busy_q && adv && tx_q)      osr_q <= msb_q ? {osr_q[DATA_WIDTH-2:0], 1'b0} : {1'b0, osr_q[DATA_WIDTH-1:1]};
    end

    assign data_out     = dout_q;
    assign clk_out      = clk_q;
    assign isr          = isr_q;
    assign isr_rdy      = isr_rdy_q;
    assign osr_empty    = osr_empty_q;
    assign ovr_set      = (op_push & ~osr_empty_q) | (launch & rx_new & isr_rdy_q);

endmodule
