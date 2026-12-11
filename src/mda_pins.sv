import mda_pkg::*;
import mda_isa_pkg::*;

// STAGE B
// Pin unit: input synchronizers, per-pin ownership and configuration, pin watchers and event bits, the per-thread PE flag,
// cfg #PIN, cfg #WATCH, wpin and rpin, the pad drive, and the routing of the pin roles of each thread to its shift engine.
module mda_pins #(
    parameter PIN_INVERT = PIN_INVERT_DEFAULT       // 1: cfg #PIN bit 17 inverts the driven level, 0: bit 17 is reserved
) (
    // clock and reset
    input  logic                    clk,
    input  logic                    rst_n,
    // INPUTS:
    input  logic [NUM_PINS-1:0]     pad_in,             // pad levels, pin n at bit n (output-only pads are tied to 0 by the wrapper)
    // EX stage
    input  logic                    ex_v,
    input  logic                    ex_sp_valid,
    input  SpOp                     ex_sp_op,
    input  Thread                   ex_thread,
    input  Instruction              ex_instr,
    input  Word                     ex_rs1_data,
    // shift engines, one bit per thread
    input  ThreadSel                eng_busy,           // a transfer is running
    input  ThreadSel                eng_data_out,       // data level of the engine
    input  ThreadSel                eng_clk_out,        // clock level of the engine
    // OUTPUTS:
    // EX stage
    output Word                     rpin_result,        // result of rpin (0 when it faults)
    output logic                    cfg_fault,          // bad cfg #PIN or cfg #WATCH (cause 010)
    output logic                    pin_fault,          // bad wpin or rpin (cause 011)
    // flags, one bit per thread
    output ThreadSel                pe,                 // PE: OR of the events of the pins the thread owns, as of this cycle
    output ThreadSel                ovr_set,            // a watcher event was lost (its event bit was already set)
    // pads
    output logic [NUM_PINS-1:0]     pad_out,            // level driven
    output logic [NUM_PINS-1:0]     pad_oe,             // output enable of the bidirectional pins (bits 16-23)
    output logic [NUM_PINS-1:0]     pin_level,          // synchronized levels (also used by the firmware loader)
    // shift engines, one bit per thread: the roles of the pins the thread owns
    output ThreadSel                eng_has_din,        // a data-in pin
    output ThreadSel                eng_has_dout,       // an engine data output pin
    output ThreadSel                eng_has_cin,        // a clock-in pin (slave pacing)
    output ThreadSel                eng_has_cout,       // an engine clock output pin (clock-out pacing)
    output ThreadSel                eng_din_level,      // level of the data-in pin
    output ThreadSel                eng_cin_level,      // level of the clock-in pin
    output ThreadSel                eng_cin_prev,       // level of the clock-in pin in the previous cycle
    output ThreadSel                eng_cin_idle,       // idle level of the clock-in pin, the clock polarity of a slave
    output ThreadSel                eng_dout_idle,      // idle level of the data output pin
    output ThreadSel                eng_cout_idle,      // idle level of the clock output pin, the clock polarity of a master
    output ThreadSel                eng_gate_ok         // no gate pin, or the gate pin is low (asserted)
);

    localparam logic [NUM_PINS-1:0] ONE = {{(NUM_PINS-1){1'b0}}, 1'b1};

    //--------------------------------------------------------------------------
    // Input synchronizers: two flops, then the previous sample. Shared by all threads.
    //--------------------------------------------------------------------------
    (* ASYNC_REG = "TRUE" *) logic [NUM_PINS-1:0] sync_meta;
    logic [NUM_PINS-1:0] level_q;       // pad value of 2 cycles ago
    logic [NUM_PINS-1:0] prev_q;        // pad value of 3 cycles ago

    always_ff @(posedge clk) begin
        sync_meta <= pad_in;
        level_q   <= sync_meta;
        prev_q    <= level_q;
    end

    assign pin_level = level_q;

    logic [NUM_PINS-1:0] rise, fall;
    assign rise = level_q & ~prev_q;
    assign fall = ~level_q & prev_q;

    //--------------------------------------------------------------------------
    // Pin state
    //--------------------------------------------------------------------------
    Thread               owner_q [0:NUM_PINS-1];
    OutSrc               osrc_q  [0:NUM_PINS-1];
    WatchMode            watch_q [0:NUM_PINS-1];
    logic [NUM_PINS-1:0] din_q;         // data-in role
    logic [NUM_PINS-1:0] cin_q;         // clock-in role
    logic [NUM_PINS-1:0] gate_q;        // gate role
    logic [NUM_PINS-1:0] od_q;          // open-drain
    logic [NUM_PINS-1:0] idle_q;        // idle level (a logical level, before the invert)
    logic [NUM_PINS-1:0] inv_q;         // output invert
    logic [NUM_PINS-1:0] direct_q;      // level written by wpin
    logic [NUM_PINS-1:0] ev_q;          // sticky event bit of the edge modes
    ThreadSel            pe_q;

    //--------------------------------------------------------------------------
    // Ownership masks: bit n of own_t is set when thread t owns pin n
    //--------------------------------------------------------------------------
    logic [NUM_PINS-1:0] own0, own1, own2;
    always_comb begin
        own0 = '0;
        own1 = '0;
        own2 = '0;
        for (int own_idx = 0; own_idx < NUM_PINS; own_idx = own_idx + 1) begin
            own0[own_idx] = (owner_q[own_idx] == THREAD_0);
            own1[own_idx] = (owner_q[own_idx] == THREAD_1);
            own2[own_idx] = (owner_q[own_idx] == THREAD_2);
        end
    end

    // pins owned by the thread in EX
    logic [NUM_PINS-1:0] own_ex;
    always_comb begin
        case (ex_thread)
            THREAD_1: own_ex = own1;
            THREAD_2: own_ex = own2;
            default:  own_ex = own0;
        endcase
    end

    //--------------------------------------------------------------------------
    // Per-pin summaries of the configuration
    //--------------------------------------------------------------------------
    logic [NUM_PINS-1:0] dout_vec;      // output source is engine data
    logic [NUM_PINS-1:0] cout_vec;      // output source is engine clock
    logic [NUM_PINS-1:0] direct_vec;    // output source is direct
    logic [NUM_PINS-1:0] live_vec;      // watcher in a live level mode (LOW or HIGH)
    logic [NUM_PINS-1:0] live_cond;     // level condition of a live mode
    always_comb begin
        dout_vec   = '0;
        cout_vec   = '0;
        direct_vec = '0;
        live_vec   = '0;
        live_cond  = '0;
        for (int sum_idx = 0; sum_idx < NUM_PINS; sum_idx = sum_idx + 1) begin
            dout_vec[sum_idx]   = (osrc_q[sum_idx] == OSRC_ENG_DATA);
            cout_vec[sum_idx]   = (osrc_q[sum_idx] == OSRC_ENG_CLK);
            direct_vec[sum_idx] = (osrc_q[sum_idx] == OSRC_DIRECT);
            live_vec[sum_idx]   = (watch_q[sum_idx] == WATCH_LOW) | (watch_q[sum_idx] == WATCH_HIGH);
            live_cond[sum_idx]  = (watch_q[sum_idx] == WATCH_HIGH) ? level_q[sum_idx] : ~level_q[sum_idx];
        end
    end

    // event of every pin as rpin and PE see it: the level condition in the live modes, the sticky bit otherwise
    logic [NUM_PINS-1:0] event_now;
    assign event_now = (live_vec & live_cond) | (~live_vec & ev_q);

    // a pin bound to its owner's engine (any role or an engine output source), and bound to an engine that is running
    logic [NUM_PINS-1:0] bound_vec, bound_busy;
    assign bound_vec  = din_q | cin_q | gate_q | dout_vec | cout_vec;
    assign bound_busy = bound_vec & (({NUM_PINS{eng_busy[0]}} & own0) | ({NUM_PINS{eng_busy[1]}} & own1) | ({NUM_PINS{eng_busy[2]}} & own2));

    //--------------------------------------------------------------------------
    // Engine routing: the roles of the pins each thread owns. Several pins with the same role are ORed.
    //--------------------------------------------------------------------------
    logic [NUM_PINS-1:0] gate_low;
    assign gate_low = gate_q & ~level_q;

    always_comb begin
        eng_has_din   = {|(din_q & own2),  |(din_q & own1),  |(din_q & own0)};
        eng_has_dout  = {|(dout_vec & own2), |(dout_vec & own1), |(dout_vec & own0)};
        eng_has_cin   = {|(cin_q & own2),  |(cin_q & own1),  |(cin_q & own0)};
        eng_has_cout  = {|(cout_vec & own2), |(cout_vec & own1), |(cout_vec & own0)};
        eng_din_level = {|(din_q & level_q & own2), |(din_q & level_q & own1), |(din_q & level_q & own0)};
        eng_cin_level = {|(cin_q & level_q & own2), |(cin_q & level_q & own1), |(cin_q & level_q & own0)};
        eng_cin_prev  = {|(cin_q & prev_q & own2),  |(cin_q & prev_q & own1),  |(cin_q & prev_q & own0)};
        eng_cin_idle  = {|(cin_q & idle_q & own2),  |(cin_q & idle_q & own1),  |(cin_q & idle_q & own0)};
        eng_dout_idle = {|(dout_vec & idle_q & own2), |(dout_vec & idle_q & own1), |(dout_vec & idle_q & own0)};
        eng_cout_idle = {|(cout_vec & idle_q & own2), |(cout_vec & idle_q & own1), |(cout_vec & idle_q & own0)};
        // the gate is fixed active-low: asserted while any gate pin is low, and always asserted without a gate pin
        eng_gate_ok   = {~(|(gate_q & own2)) | (|(gate_low & own2)),
                         ~(|(gate_q & own1)) | (|(gate_low & own1)),
                         ~(|(gate_q & own0)) | (|(gate_low & own0))};
    end

    //--------------------------------------------------------------------------
    // Watchers. An edge is seen in the cycle the synchronized level changes. The qualified edge (mode 011) needs the
    // clock-in pin of the owning thread to be high in the same cycle (both pass through the same synchronizers).
    //--------------------------------------------------------------------------
    logic [NUM_PINS-1:0] hit;           // the event of an edge mode occurs in this cycle
    always_comb begin
        hit = '0;
        for (int hit_idx = 0; hit_idx < NUM_PINS; hit_idx = hit_idx + 1) begin
            case (watch_q[hit_idx])
                WATCH_POS:   hit[hit_idx] = rise[hit_idx];
                WATCH_NEG:   hit[hit_idx] = fall[hit_idx];
                WATCH_ANY:   hit[hit_idx] = rise[hit_idx] | fall[hit_idx];
                WATCH_QEDGE: hit[hit_idx] = (rise[hit_idx] | fall[hit_idx])
                                          & (|({owner_q[hit_idx] == THREAD_2, owner_q[hit_idx] == THREAD_1, owner_q[hit_idx] == THREAD_0}
                                               & eng_cin_level));
                default:     hit[hit_idx] = 1'b0;
            endcase
        end
    end

    //--------------------------------------------------------------------------
    // EX decode. The fields follow Instruction Encoding.md.
    //--------------------------------------------------------------------------
    logic       op_cfg, op_cfg_pin, op_cfg_watch, op_wpin, op_rpin;
    CfgTarget   cfg_target;
    RpinMode    rpin_mode;
    logic [4:0] wpin_num, rpin_num;
    assign op_cfg       = ex_v & ex_sp_valid & (ex_sp_op == SP_CFG);
    assign cfg_target   = ex_instr[8:6];
    assign op_cfg_pin   = op_cfg & (cfg_target == CFG_TGT_PIN);
    assign op_cfg_watch = op_cfg & (cfg_target == CFG_TGT_WATCH);
    assign op_wpin      = ex_v & ex_sp_valid & (ex_sp_op == SP_WPIN);
    assign op_rpin      = ex_v & ex_sp_valid & (ex_sp_op == SP_RPIN);
    assign wpin_num     = {ex_instr[13], ex_instr[9:6]};
    assign rpin_num     = ex_instr[12:8];
    assign rpin_mode    = ex_instr[7:5];

    // cfg value fields (cfg #PIN, and cfg #WATCH for the pin and the watcher mode)
    logic [NUM_PINS-1:0] cfg_hit;       // one-hot target pin, all zero for a pin number above 23
    WatchMode            cfg_mode;
    OutSrc               cfg_osrc;
    OwnerCode            cfg_owner;
    logic                cfg_din, cfg_cin, cfg_gate, cfg_od, cfg_idle, cfg_inv;
    assign cfg_hit   = ONE << ex_rs1_data[PINCFG_PIN_HI:PINCFG_PIN_LO];
    assign cfg_mode  = ex_rs1_data[PINCFG_WATCH_HI:PINCFG_WATCH_LO];
    assign cfg_osrc  = ex_rs1_data[PINCFG_OSRC_HI:PINCFG_OSRC_LO];
    assign cfg_owner = ex_rs1_data[PINCFG_OWNER_HI:PINCFG_OWNER_LO];
    assign cfg_din   = ex_rs1_data[PINCFG_DATA_IN];
    assign cfg_cin   = ex_rs1_data[PINCFG_CLK_IN];
    assign cfg_gate  = ex_rs1_data[PINCFG_GATE];
    assign cfg_od    = ex_rs1_data[PINCFG_OD];
    assign cfg_idle  = ex_rs1_data[PINCFG_IDLE];
    assign cfg_inv   = ex_rs1_data[PINCFG_INVERT];

    //--------------------------------------------------------------------------
    // cfg #PIN and cfg #WATCH checks. A rejected cfg has no effect.
    //--------------------------------------------------------------------------
    logic cfg_in_range, cfg_owned, cfg_can_in, cfg_can_out, cfg_can_od, cfg_bound_busy;
    logic cfg_watch_on, cfg_transfer, cfg_pin_reserved, cfg_watch_reserved, cfg_pin_bad_cap;
    logic cfg_pin_fault, cfg_watch_fault;
    Thread cfg_new_owner;

    always_comb begin
        cfg_in_range   = |cfg_hit;
        cfg_owned      = |(cfg_hit & own_ex);
        cfg_can_in     = |(cfg_hit & (PIN_MASK_UI | PIN_MASK_UIO));
        cfg_can_out    = |(cfg_hit & (PIN_MASK_UO | PIN_MASK_UIO));
        cfg_can_od     = |(cfg_hit & PIN_MASK_UIO);
        cfg_bound_busy = |(cfg_hit & bound_busy);
        cfg_watch_on   = (cfg_mode[1:0] != 2'b00);     // 000 and 100 are both OFF
        cfg_transfer   = (cfg_owner == OWN_NEXT) | (cfg_owner == OWN_PREV);
        // bits above the packing must be zero, and bit 17 too when the invert stage is not built
        cfg_pin_reserved   = (|ex_rs1_data[DATA_WIDTH-1:PINCFG_INVERT+1]) | ((PIN_INVERT == 0) & cfg_inv) | (cfg_owner == 2'd3);
        cfg_watch_reserved = |ex_rs1_data[DATA_WIDTH-1:PINCFG_WATCH_HI+1];
        // a role or option that the pin group cannot do: ui pins only read, uo pins only drive, open-drain needs a uio pin
        cfg_pin_bad_cap = (((cfg_osrc != OSRC_OFF) | cfg_inv) & ~cfg_can_out)
                        | ((cfg_din | cfg_cin | cfg_gate | cfg_watch_on) & ~cfg_can_in)
                        | (cfg_od & ~cfg_can_od);
        // a transfer ignores the other fields, but not a pin bound to a running engine
        cfg_pin_fault   = ~cfg_in_range | ~cfg_owned | cfg_pin_reserved | (cfg_transfer ? cfg_bound_busy : cfg_pin_bad_cap);
        cfg_watch_fault = ~cfg_in_range | ~cfg_owned | cfg_watch_reserved | (cfg_watch_on & ~cfg_can_in);
        // the next thread of thread i is (i + 1) mod 3, the previous one (i - 1) mod 3
        case (ex_thread)
            THREAD_1: cfg_new_owner = (cfg_owner == OWN_NEXT) ? THREAD_2 : THREAD_0;
            THREAD_2: cfg_new_owner = (cfg_owner == OWN_NEXT) ? THREAD_0 : THREAD_1;
            default:  cfg_new_owner = (cfg_owner == OWN_NEXT) ? THREAD_1 : THREAD_2;
        endcase
    end

    assign cfg_fault = (op_cfg_pin & cfg_pin_fault) | (op_cfg_watch & cfg_watch_fault);

    logic cfg_pin_commit, cfg_watch_commit;
    assign cfg_pin_commit   = op_cfg_pin & ~cfg_pin_fault;
    assign cfg_watch_commit = op_cfg_watch & ~cfg_watch_fault;

    // configuring or transferring a pin clears its event bit (this clear wins over an event in the same cycle: an edge seen
    // while the new configuration is written is from before the arming)
    logic [NUM_PINS-1:0] cfg_clear;
    assign cfg_clear = {NUM_PINS{cfg_pin_commit | cfg_watch_commit}} & cfg_hit;

    //--------------------------------------------------------------------------
    // wpin and rpin
    //--------------------------------------------------------------------------
    logic [NUM_PINS-1:0] wpin_hit, rpin_hit;
    assign wpin_hit = ONE << wpin_num;
    assign rpin_hit = ONE << rpin_num;

    logic wpin_fault, wpin_commit;
    assign wpin_fault  = op_wpin & ~(|(wpin_hit & own_ex & direct_vec));   // pin exists, is owned and is driven directly
    assign wpin_commit = op_wpin & ~wpin_fault;

    logic                rpin_pending, rpin_bad, rpin_fault;
    logic [NUM_PINS-1:0] rpin_clear;    // event bits cleared by rpin (an event in the same cycle wins)
    always_comb begin
        rpin_pending = (rpin_mode == RPIN_PEND) | (rpin_mode == RPIN_PEND_CLR);
        // the level mode needs a readable pin, the event modes an owned readable pin, the pending modes no pin at all
        if (rpin_pending)                  rpin_bad = 1'b0;
        else if (rpin_mode == RPIN_LEVEL)  rpin_bad = ~(|(rpin_hit & (PIN_MASK_UI | PIN_MASK_UIO)));
        else                               rpin_bad = ~(|(rpin_hit & (PIN_MASK_UI | PIN_MASK_UIO) & own_ex));
        rpin_fault = op_rpin & rpin_bad;
        rpin_result = '0;
        rpin_clear  = '0;
        if (op_rpin && !rpin_bad) begin
            case (rpin_mode)
                RPIN_LEVEL:     rpin_result = {{(DATA_WIDTH-1){1'b0}}, |(rpin_hit & level_q)};
                RPIN_EVENT:     rpin_result = {{(DATA_WIDTH-1){1'b0}}, |(rpin_hit & event_now)};
                RPIN_EVENT_CLR: begin
                    rpin_result = {{(DATA_WIDTH-1){1'b0}}, |(rpin_hit & event_now)};
                    rpin_clear  = rpin_hit;
                end
                RPIN_PEND:      rpin_result = {{(DATA_WIDTH-NUM_PINS){1'b0}}, event_now & own_ex};
                RPIN_PEND_CLR: begin
                    rpin_result = {{(DATA_WIDTH-NUM_PINS){1'b0}}, event_now & own_ex};
                    rpin_clear  = event_now & own_ex;
                end
                default:        rpin_result = '0;
            endcase
        end
    end

    assign pin_fault = wpin_fault | rpin_fault;

    //--------------------------------------------------------------------------
    // Next state of the fields that PE depends on (owner, watcher mode, event bit), so that PE can be registered
    // from the next state and still be current in the cycle it is read
    //--------------------------------------------------------------------------
    Thread               owner_next [0:NUM_PINS-1];
    WatchMode            watch_next [0:NUM_PINS-1];
    logic [NUM_PINS-1:0] ev_next;
    always_comb begin
        ev_next = '0;
        for (int nxt_idx = 0; nxt_idx < NUM_PINS; nxt_idx = nxt_idx + 1) begin
            owner_next[nxt_idx] = owner_q[nxt_idx];
            watch_next[nxt_idx] = watch_q[nxt_idx];
            if (cfg_clear[nxt_idx]) begin
                if (cfg_watch_commit) begin
                    watch_next[nxt_idx] = cfg_mode;
                end else if (cfg_transfer) begin
                    owner_next[nxt_idx] = cfg_new_owner;
                    watch_next[nxt_idx] = WATCH_OFF;
                end else begin
                    watch_next[nxt_idx] = cfg_mode;
                end
                ev_next[nxt_idx] = 1'b0;
            end else begin
                ev_next[nxt_idx] = hit[nxt_idx] | (ev_q[nxt_idx] & ~rpin_clear[nxt_idx]);
            end
        end
    end

    // PE of the next cycle, from the next state and the level that the synchronizer moves up next
    logic [NUM_PINS-1:0] live_next, live_cond_next, event_next;
    ThreadSel            pe_next;
    always_comb begin
        live_next      = '0;
        live_cond_next = '0;
        for (int pen_idx = 0; pen_idx < NUM_PINS; pen_idx = pen_idx + 1) begin
            live_next[pen_idx]      = (watch_next[pen_idx] == WATCH_LOW) | (watch_next[pen_idx] == WATCH_HIGH);
            live_cond_next[pen_idx] = (watch_next[pen_idx] == WATCH_HIGH) ? sync_meta[pen_idx] : ~sync_meta[pen_idx];
        end
        event_next = (live_next & live_cond_next) | (~live_next & ev_next);
        pe_next = '0;
        for (int pe_idx = 0; pe_idx < NUM_PINS; pe_idx = pe_idx + 1) begin
            pe_next = pe_next | ({NUM_THREADS{event_next[pe_idx]}}
                                 & {owner_next[pe_idx] == THREAD_2, owner_next[pe_idx] == THREAD_1, owner_next[pe_idx] == THREAD_0});
        end
    end

    assign pe = pe_q;

    // a watcher event while the event bit is still set is lost: OVR in the thread that owns the pin
    logic [NUM_PINS-1:0] lost;
    assign lost    = hit & ev_q & ~cfg_clear;
    assign ovr_set = {|(lost & own2), |(lost & own1), |(lost & own0)};

    //--------------------------------------------------------------------------
    // State update
    //--------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            din_q    <= '0;
            cin_q    <= '0;
            gate_q   <= '0;
            od_q     <= '0;
            idle_q   <= '0;
            inv_q    <= '0;
            direct_q <= '0;
            ev_q     <= '0;
            pe_q     <= '0;
            // pin n belongs to thread (n mod 3) at reset
            for (int rst_idx = 0; rst_idx < NUM_PINS; rst_idx = rst_idx + 3) begin
                owner_q[rst_idx]     <= THREAD_0;
                owner_q[rst_idx + 1] <= THREAD_1;
                owner_q[rst_idx + 2] <= THREAD_2;
            end
            for (int clr_idx = 0; clr_idx < NUM_PINS; clr_idx = clr_idx + 1) begin
                osrc_q[clr_idx]  <= OSRC_OFF;
                watch_q[clr_idx] <= WATCH_OFF;
            end
        end else begin
            ev_q <= ev_next;
            pe_q <= pe_next;
            for (int upd_idx = 0; upd_idx < NUM_PINS; upd_idx = upd_idx + 1) begin
                owner_q[upd_idx] <= owner_next[upd_idx];
                watch_q[upd_idx] <= watch_next[upd_idx];
                if (cfg_pin_commit && cfg_hit[upd_idx]) begin
                    if (cfg_transfer) begin
                        // a transfer resets the pin to idle, so the new owner starts clean
                        osrc_q[upd_idx]   <= OSRC_OFF;
                        din_q[upd_idx]    <= 1'b0;
                        cin_q[upd_idx]    <= 1'b0;
                        gate_q[upd_idx]   <= 1'b0;
                        od_q[upd_idx]     <= 1'b0;
                        idle_q[upd_idx]   <= 1'b0;
                        inv_q[upd_idx]    <= 1'b0;
                        direct_q[upd_idx] <= 1'b0;
                    end else begin
                        osrc_q[upd_idx]   <= cfg_osrc;
                        din_q[upd_idx]    <= cfg_din;
                        cin_q[upd_idx]    <= cfg_cin;
                        gate_q[upd_idx]   <= cfg_gate;
                        od_q[upd_idx]     <= cfg_od;
                        idle_q[upd_idx]   <= cfg_idle;
                        inv_q[upd_idx]    <= cfg_inv;
                        direct_q[upd_idx] <= cfg_idle;      // a pin driven directly starts at its idle level (A8)
                    end
                end else if (wpin_commit && wpin_hit[upd_idx]) begin
                    direct_q[upd_idx] <= ex_rs1_data[0];
                end
            end
        end
    end

    //--------------------------------------------------------------------------
    // Pad drive. The logical level (the wpin level, or the engine level while its transfer runs, else the idle level) is
    // inverted first, then the open-drain release applies to the inverted level. A uo pin drives 0 while its source is off.
    //--------------------------------------------------------------------------
    logic     drv_level, drv_on;
    ThreadSel drv_sel;
    always_comb begin
        pad_out   = '0;
        pad_oe    = '0;
        drv_level = 1'b0;
        drv_on    = 1'b0;
        drv_sel   = '0;
        for (int pad_idx = 0; pad_idx < NUM_PINS; pad_idx = pad_idx + 1) begin
            drv_sel = {owner_q[pad_idx] == THREAD_2, owner_q[pad_idx] == THREAD_1, owner_q[pad_idx] == THREAD_0};
            case (osrc_q[pad_idx])
                OSRC_DIRECT:   drv_level = direct_q[pad_idx];
                OSRC_ENG_DATA: drv_level = (|(drv_sel & eng_busy)) ? (|(drv_sel & eng_data_out)) : idle_q[pad_idx];
                OSRC_ENG_CLK:  drv_level = (|(drv_sel & eng_busy)) ? (|(drv_sel & eng_clk_out))  : idle_q[pad_idx];
                default:       drv_level = 1'b0;
            endcase
            drv_on    = (osrc_q[pad_idx] != OSRC_OFF);
            drv_level = drv_level ^ inv_q[pad_idx];
            pad_out[pad_idx] = drv_on & drv_level & ~od_q[pad_idx];
            pad_oe[pad_idx]  = drv_on & ~(od_q[pad_idx] & drv_level);
        end
        // ui pins never drive, uo pins have no output enable
        pad_out = pad_out & (PIN_MASK_UO | PIN_MASK_UIO);
        pad_oe  = pad_oe & PIN_MASK_UIO;
    end

endmodule
