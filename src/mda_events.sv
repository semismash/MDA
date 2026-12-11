import mda_pkg::*;
import mda_isa_pkg::*;

// STAGE B
// Timing and event unit of the three threads: dl, dlrg and waitev (thread sleep), the per-thread timers (cfg #TMR), the
// doorbells and the flag acknowledges of flg, and the check of the reserved cfg targets.
module mda_events (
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
    // flags of the three threads, as seen in this cycle
    input  Flags        view0,
    input  Flags        view1,
    input  Flags        view2,
    // OUTPUTS:
    output ThreadSel    sleep_mask,     // bit t: thread t is asleep (to mda_sched)
    // flag updates, one bit per thread (u: update, f: new value)
    output ThreadSel    u_msg_n,
    output ThreadSel    f_msg_n,
    output ThreadSel    u_msg_p,
    output ThreadSel    f_msg_p,
    output ThreadSel    u_tmr,
    output ThreadSel    f_tmr,
    output ThreadSel    ovr_set,        // a doorbell rung while still set: OVR in the sender
    output logic        ack_err,        // flg: clear ERR and its cause in the thread in EX
    output logic        ack_ovr,        // flg: clear OVR in the thread in EX
    // faults of the thread in EX
    output logic        cfg_fault,      // cfg with a reserved target (cause 010)
    output logic        waitev_fault    // waitev with an empty mask (cause 101)
);

    //--------------------------------------------------------------------------
    // EX decode. The fields follow Instruction Encoding.md.
    //--------------------------------------------------------------------------
    logic     op_dl, op_dlrg, op_waitev, op_flg, op_cfg, op_cfg_tmr;
    CfgTarget cfg_target;
    ThreadSel ex_sel;
    assign op_dl      = ex_v & ex_sp_valid & (ex_sp_op == SP_DL);
    assign op_dlrg    = ex_v & ex_sp_valid & (ex_sp_op == SP_DLRG);
    assign op_waitev  = ex_v & ex_sp_valid & (ex_sp_op == SP_WAITEV);
    assign op_flg     = ex_v & ex_sp_valid & (ex_sp_op == SP_FLG);
    assign op_cfg     = ex_v & ex_sp_valid & (ex_sp_op == SP_CFG);
    assign cfg_target = ex_instr[8:6];
    assign op_cfg_tmr = op_cfg & (cfg_target == CFG_TGT_TMR);
    assign ex_sel     = {ex_thread == THREAD_2, ex_thread == THREAD_1, ex_thread == THREAD_0};

    // targets 110 and 111 are reserved
    assign cfg_fault = op_cfg & (cfg_target[2:1] == 2'b11);

    // delay of dl (10 bits) and dlrg (rs1 plus a 7-bit offset, 32 bits, wraps)
    Word dl_count;
    assign dl_count = op_dl ? {{(DATA_WIDTH-10){1'b0}}, ex_instr[15:6]}
                            : (ex_rs1_data + {{(DATA_WIDTH-7){1'b0}}, ex_instr[15:13], ex_instr[9:6]});

    // waitev fields: bit 6 ALL (0 ANY), bit 7 CLEAR (0 SET), bit 8 CONSUME, delay {15:13, 9}
    Flags       ev_mask;
    logic       ev_all, ev_clear, ev_consume;
    logic [3:0] ev_delay;
    assign ev_mask    = ex_rs1_data[FLAGS_WIDTH-1:0];
    assign ev_all     = ex_instr[6];
    assign ev_clear   = ex_instr[7];
    assign ev_consume = ex_instr[8];
    assign ev_delay   = {ex_instr[15:13], ex_instr[9]};

    assign waitev_fault = op_waitev & (ev_mask == '0);

    // flags of the thread in EX
    Flags view_ex;
    always_comb begin
        case (ex_thread)
            THREAD_1: view_ex = view1;
            THREAD_2: view_ex = view2;
            default:  view_ex = view0;
        endcase
    end

    // the four conditions of joc: ALL+SET all set, ANY+SET any set, ALL+CLEAR none set, ANY+CLEAR not all set
    logic ex_cond;
    Flags ex_selected;
    assign ex_selected = view_ex & ev_mask;
    assign ex_cond = ev_clear ? (ev_all ? (ex_selected == '0) : (ex_selected != ev_mask))
                              : (ev_all ? (ex_selected == ev_mask) : (ex_selected != '0));

    logic ex_wait_now, ex_wake_now;
    assign ex_wake_now = op_waitev & ~waitev_fault & ex_cond;           // the condition already holds: fall through
    assign ex_wait_now = op_waitev & ~waitev_fault & ~ex_cond;          // sleep until it holds

    //--------------------------------------------------------------------------
    // Waiters: one per thread, checked in every cycle while the thread waits
    //--------------------------------------------------------------------------
    logic       wait_q    [0:NUM_THREADS-1];
    Flags       wmask_q   [0:NUM_THREADS-1];
    logic       wall_q    [0:NUM_THREADS-1];
    logic       wclear_q  [0:NUM_THREADS-1];
    logic       wcons_q   [0:NUM_THREADS-1];
    logic [3:0] wdelay_q  [0:NUM_THREADS-1];

    Flags     wview    [0:NUM_THREADS-1];
    Flags     wsel;                             // selected flags of the waiter being evaluated
    ThreadSel wake;                             // the waiter of thread t sees its condition in this cycle
    ThreadSel wsel_n, wsel_p, wsel_t;           // MSG_N, MSG_P and TMR among the selected flags of each waiter
    always_comb begin
        wview[0] = view0;
        wview[1] = view1;
        wview[2] = view2;
        wake   = '0;
        wsel   = '0;
        wsel_n = '0;
        wsel_p = '0;
        wsel_t = '0;
        for (int wk_idx = 0; wk_idx < NUM_THREADS; wk_idx = wk_idx + 1) begin
            wsel = wview[wk_idx] & wmask_q[wk_idx];
            wake[wk_idx] = wait_q[wk_idx] & (wclear_q[wk_idx]
                ? (wall_q[wk_idx] ? (wsel == '0) : (wsel != wmask_q[wk_idx]))
                : (wall_q[wk_idx] ? (wsel == wmask_q[wk_idx]) : (wsel != '0)));
            wsel_n[wk_idx] = wsel[FLAG_MSG_N];
            wsel_p[wk_idx] = wsel[FLAG_MSG_P];
            wsel_t[wk_idx] = wsel[FLAG_TMR];
        end
    end

    // consume: when a SET wait wakes, the selected sticky event flags that are set (MSG_N, MSG_P, TMR) are cleared
    ThreadSel cons_n, cons_p, cons_t;
    logic     ex_cons;
    always_comb begin
        ex_cons = ex_wake_now & ev_consume & ~ev_clear;
        cons_n  = {NUM_THREADS{ex_cons & ex_selected[FLAG_MSG_N]}} & ex_sel;
        cons_p  = {NUM_THREADS{ex_cons & ex_selected[FLAG_MSG_P]}} & ex_sel;
        cons_t  = {NUM_THREADS{ex_cons & ex_selected[FLAG_TMR]}}   & ex_sel;
        for (int cs_idx = 0; cs_idx < NUM_THREADS; cs_idx = cs_idx + 1) begin
            if (wake[cs_idx] && wcons_q[cs_idx] && !wclear_q[cs_idx]) begin
                cons_n[cs_idx] = wsel_n[cs_idx];
                cons_p[cs_idx] = wsel_p[cs_idx];
                cons_t[cs_idx] = wsel_t[cs_idx];
            end
        end
    end

    //--------------------------------------------------------------------------
    // Sleep counters and waiter state.
    // A sleeping thread keeps its slot, but its fetched instruction is dropped and its PC holds (mda_sched). A thread whose
    // counter is loaded with N at the end of cycle e may fetch again from cycle e + N - 2, so its next instruction executes at
    // the first slot at or after e + N, and never before e + 3 (dl N, assumption A3). The counter is loaded with N for dl and
    // dlrg, and with delay + 3 when a waitev wakes, so the next instruction runs one slot after the first slot at or after
    // (the cycle in which the condition was met) + delay (Events.md, post-event delay). The thread is asleep while the
    // counter is above 3 or its waiter waits.
    //--------------------------------------------------------------------------
    Word sleep_q [0:NUM_THREADS-1];

    always_comb begin
        sleep_mask = '0;
        for (int sm_idx = 0; sm_idx < NUM_THREADS; sm_idx = sm_idx + 1) begin
            sleep_mask[sm_idx] = wait_q[sm_idx] | (sleep_q[sm_idx] > 32'd3);
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int sr_idx = 0; sr_idx < NUM_THREADS; sr_idx = sr_idx + 1) begin
                sleep_q[sr_idx] <= '0;
                wait_q[sr_idx]  <= 1'b0;
            end
        end else begin
            for (int su_idx = 0; su_idx < NUM_THREADS; su_idx = su_idx + 1) begin
                if (ex_sel[su_idx] && (op_dl || op_dlrg)) begin
                    sleep_q[su_idx] <= dl_count;
                end else if (ex_sel[su_idx] && ex_wake_now) begin
                    sleep_q[su_idx] <= {{(DATA_WIDTH-5){1'b0}}, {1'b0, ev_delay} + 5'd3};
                end else if (wake[su_idx]) begin
                    sleep_q[su_idx] <= {{(DATA_WIDTH-5){1'b0}}, {1'b0, wdelay_q[su_idx]} + 5'd3};
                    wait_q[su_idx]  <= 1'b0;
                end else if (sleep_q[su_idx] != '0) begin
                    sleep_q[su_idx] <= sleep_q[su_idx] - 32'd1;
                end
                if (ex_sel[su_idx] && ex_wait_now) wait_q[su_idx] <= 1'b1;
            end
        end
    end

    // waiter parameters (payload, qualified by wait_q)
    always_ff @(posedge clk) begin
        for (int wp_idx = 0; wp_idx < NUM_THREADS; wp_idx = wp_idx + 1) begin
            if (ex_sel[wp_idx] && ex_wait_now) begin
                wmask_q[wp_idx]  <= ev_mask;
                wall_q[wp_idx]   <= ev_all;
                wclear_q[wp_idx] <= ev_clear;
                wcons_q[wp_idx]  <= ev_consume;
                wdelay_q[wp_idx] <= ev_delay;
            end
        end
    end

    //--------------------------------------------------------------------------
    // Timers: a non-zero cfg #TMR count arms the timer, 0 disarms it. Both clear TMR, and this clear wins over an expiry
    // in the same cycle (re-arming hides events from before it). The flag is set count + 1 cycles after the cfg.
    //--------------------------------------------------------------------------
    logic     tmr_armed_q [0:NUM_THREADS-1];
    Word      tmr_cnt_q   [0:NUM_THREADS-1];
    ThreadSel tmr_expire, tmr_cfg;
    always_comb begin
        tmr_cfg    = {NUM_THREADS{op_cfg_tmr}} & ex_sel;
        tmr_expire = '0;
        for (int te_idx = 0; te_idx < NUM_THREADS; te_idx = te_idx + 1) begin
            tmr_expire[te_idx] = tmr_armed_q[te_idx] & (tmr_cnt_q[te_idx] == '0);
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int tr_idx = 0; tr_idx < NUM_THREADS; tr_idx = tr_idx + 1) begin
                tmr_armed_q[tr_idx] <= 1'b0;
                tmr_cnt_q[tr_idx]   <= '0;
            end
        end else begin
            for (int tu_idx = 0; tu_idx < NUM_THREADS; tu_idx = tu_idx + 1) begin
                if (tmr_cfg[tu_idx]) begin
                    tmr_armed_q[tu_idx] <= (ex_rs1_data != '0);
                    tmr_cnt_q[tu_idx]   <= ex_rs1_data;
                end else if (tmr_expire[tu_idx]) begin
                    tmr_armed_q[tu_idx] <= 1'b0;
                end else if (tmr_armed_q[tu_idx]) begin
                    tmr_cnt_q[tu_idx]   <= tmr_cnt_q[tu_idx] - 32'd1;
                end
            end
        end
    end

    //--------------------------------------------------------------------------
    // flg: bit 6 ack ERR, 7 ack OVR, 8 ack MSG_N, 9 ack MSG_P, 10 ring the next thread, 11 ring the previous thread.
    // Ringing the next thread sets its MSG_P, ringing the previous thread sets its MSG_N. A ring is visible to the receiver
    // from the next cycle.
    //--------------------------------------------------------------------------
    logic     ring_next, ring_prev;
    ThreadSel next_sel, prev_sel;       // the next and the previous thread of the thread in EX
    assign ack_err   = op_flg & ex_instr[6];
    assign ack_ovr   = op_flg & ex_instr[7];
    assign ring_next = op_flg & ex_instr[10];
    assign ring_prev = op_flg & ex_instr[11];
    assign next_sel  = {ex_sel[1], ex_sel[0], ex_sel[2]};
    assign prev_sel  = {ex_sel[0], ex_sel[2], ex_sel[1]};

    ThreadSel set_n, set_p, clr_n, clr_p;
    assign set_n = {NUM_THREADS{ring_prev}} & prev_sel;
    assign set_p = {NUM_THREADS{ring_next}} & next_sel;
    assign clr_n = ({NUM_THREADS{op_flg & ex_instr[8]}} & ex_sel) | cons_n;
    assign clr_p = ({NUM_THREADS{op_flg & ex_instr[9]}} & ex_sel) | cons_p;

    // a set and a clear in the same cycle: the set wins
    assign u_msg_n = set_n | clr_n;
    assign f_msg_n = set_n;
    assign u_msg_p = set_p | clr_p;
    assign f_msg_p = set_p;

    // TMR: an expiry sets the flag (and wins over a consume), a cfg #TMR clears it (and wins over an expiry)
    assign u_tmr = tmr_expire | tmr_cfg | cons_t;
    assign f_tmr = tmr_expire & ~tmr_cfg;

    // ringing a doorbell that is still set: OVR in the sender
    logic ring_lost;
    always_comb begin
        ring_lost = 1'b0;
        case (ex_thread)
            THREAD_1: ring_lost = (ring_next & view2[FLAG_MSG_P]) | (ring_prev & view0[FLAG_MSG_N]);
            THREAD_2: ring_lost = (ring_next & view0[FLAG_MSG_P]) | (ring_prev & view1[FLAG_MSG_N]);
            default:  ring_lost = (ring_next & view1[FLAG_MSG_P]) | (ring_prev & view2[FLAG_MSG_N]);
        endcase
    end
    assign ovr_set = {NUM_THREADS{ring_lost}} & ex_sel;

endmodule
