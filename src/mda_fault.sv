import mda_pkg::*;
import mda_isa_pkg::*;

// fault collector: turns the fault sources of the EX instruction into the ERR and OVR updates of its thread's flags
module mda_fault (
    // INPUTS:
    input  logic    ex_v,               // the EX stage holds a real instruction
    input  logic    illegal,            // illegal instruction (from the decoder, via mda_id_ex)
    input  logic    lsu_fault,          // load/store fault (from the LSU)
    input  logic    lsu_fault_type,     // low = misaligned, high = out of bounds
    // ----------------------------------------------------------------------
    // STAGE B: fault sources of the sp_* instructions, one strobe per cause. A real instruction can trip at most one of
    // these (each is checked by exactly one Stage B unit), so they are combined by priority only to keep the code uniform.
    input  logic    sp_fault_cfg,       // bad cfg (cause 010): target out of range, not owned, or an unsupported combination for the pin
    input  logic    sp_fault_pin,       // bad pin access (cause 011): rpin/wpin on a pin not owned, or out of range
    input  logic    sp_fault_engine,    // bad engine launch (cause 100): inp/outp/push/pull with no pins configured for the engine
    input  logic    sp_fault_waitev,    // bad waitev (cause 101): reserved mask bits set
    // ----------------------------------------------------------------------
    input  logic    err_now,            // the ERR flag of the thread in EX
    // OUTPUTS: (to the flags of the thread in EX, which the wrapper selects)
    output logic    u_err,              // set ERR and latch the cause (first fault only)
    output logic    f_err,
    output Cause    f_errc,             // fault cause
    output logic    u_ovr,              // set OVR (a second fault while ERR is already set)
    output logic    f_ovr
);

    logic any_fault;
    Cause cause;

    // a decoded-illegal instruction is a no-op, so it never reaches the LSU with an access: the two sources cannot fire together
    always_comb begin
        any_fault = 1'b0;
        cause     = CAUSE_ILLEGAL;
        if (ex_v) begin
            if (lsu_fault) begin
                any_fault = 1'b1;
                cause     = lsu_fault_type ? CAUSE_OUT_OF_BOUNDS : CAUSE_MISALIGNED;
            end else if (illegal) begin
                any_fault = 1'b1;
                cause     = CAUSE_ILLEGAL;
            // ------------------------------------------------------------------
            // STAGE B: the four new causes. Priority order only matters if a Stage B unit ever misbehaves and raises more
            // than one strobe at once, which should not happen; it is fixed here so behavior stays deterministic regardless.
            end else if (sp_fault_cfg) begin
                any_fault = 1'b1;
                cause     = CAUSE_BAD_CFG;
            end else if (sp_fault_pin) begin
                any_fault = 1'b1;
                cause     = CAUSE_BAD_PIN_ACCESS;
            end else if (sp_fault_engine) begin
                any_fault = 1'b1;
                cause     = CAUSE_BAD_ENGINE_LAUNCH;
            end else if (sp_fault_waitev) begin
                any_fault = 1'b1;
                cause     = CAUSE_BAD_WAITEV;
            // ------------------------------------------------------------------
            end
        end
    end

    assign u_err  = any_fault & ~err_now;   // the cause of the first fault is the one that stays
    assign f_err  = 1'b1;
    assign f_errc = cause;
    assign u_ovr  = any_fault & err_now;    // a second fault while ERR is set overruns
    assign f_ovr  = 1'b1;

endmodule
