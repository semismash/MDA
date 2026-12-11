import mda_pkg::*;

// Tiny Tapeout wrapper: reset synchronizer, the firmware loader, and the 24 pins mapped onto the ui, uo and uio groups.
// The module name must match top_module in info.yaml.
// STAGE B: the Stage A harness (automatic go after reset, trace hash on uo_out) is replaced by the SPI-slave loader and the
// real pins. Pins #0-#7 are ui_in, #8-#15 are uo_out, #16-#23 are uio. While the loader is active, pin #8 carries its error level.
// ------------------------------------------------------------------------------
module tt_um_mda #(
    parameter HAS_STAGE_B = 1
) (
// ------------------------------------------------------------------------------
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);

    // reset: both edges synchronized, the synchronized signal drives the asynchronous reset of every flop
    logic rst_n_sync;
    mda_sync #(.WIDTH(1)) u_rst_sync (
        .clk (clk),
        .d   (rst_n),
        .q   (rst_n_sync)
    );

    // STAGE B: the loader replaces the automatic go pulse. It drives the entry points and the memory write ports of mda_top.
    // ------------------------------------------------------------------------------
    logic [NUM_PINS-1:0] pad_in, pad_out, pad_oe, pin_level;
    logic                ld_active, ld_error, ld_go, ld_imem_we, ld_dmem_we;
    PcAddr               ld_entry0, ld_entry1, ld_entry2, ld_imem_addr;
    Instruction          ld_imem_data;
    DmemWordAddr         ld_dmem_addr;
    Word                 ld_dmem_data;

    mda_loader u_loader (
        .clk       (clk),
        .rst_n     (rst_n_sync),
        .sclk      (pin_level[LDR_PIN_CLK]),
        .mosi      (pin_level[LDR_PIN_DATA]),
        .cs_n      (pin_level[LDR_PIN_EN]),
        .active    (ld_active),
        .error     (ld_error),
        .go        (ld_go),
        .entry_pc0 (ld_entry0),
        .entry_pc1 (ld_entry1),
        .entry_pc2 (ld_entry2),
        .imem_we   (ld_imem_we),
        .imem_addr (ld_imem_addr),
        .imem_data (ld_imem_data),
        .dmem_we   (ld_dmem_we),
        .dmem_addr (ld_dmem_addr),
        .dmem_data (ld_dmem_data)
    );
    // ------------------------------------------------------------------------------

    logic         tr_valid, tr_rd_we, tr_zn_we, tr_z, tr_n, tr_c_we, tr_c, tr_taken, tr_fault, tr_ld_valid;
    Thread        tr_thread, tr_ld_thread;
    PcAddr        tr_pc;
    Instruction   tr_instr;
    RegAddr       tr_rd, tr_ld_rd;
    Word          tr_wdata, tr_mem_addr, tr_ld_data;
    Flags         tr_flags;
    Cause         tr_fault_cause;

    mda_top #(
        .HAS_STAGE_B (HAS_STAGE_B)     // STAGE B: forwarded from this module's own parameter
    ) u_top (
        .clk            (clk),
        .rst_n          (rst_n_sync),
        // STAGE B: go, the entry points and the memory writes come from the loader (they were tied off in Stage A)
        // ------------------------------------------------------------------------------
        .go             (ld_go),
        .entry_pc0      (ld_entry0),
        .entry_pc1      (ld_entry1),
        .entry_pc2      (ld_entry2),
        .imem_ld_we     (ld_imem_we),
        .imem_ld_addr   (ld_imem_addr),
        .imem_ld_data   (ld_imem_data),
        .dmem_ld_we     (ld_dmem_we),
        .dmem_ld_addr   (ld_dmem_addr),
        .dmem_ld_data   (ld_dmem_data),
        .pad_in         (pad_in),
        .pad_out        (pad_out),
        .pad_oe         (pad_oe),
        .pin_level      (pin_level),
        // ------------------------------------------------------------------------------
        .tr_valid       (tr_valid),
        .tr_thread      (tr_thread),
        .tr_pc          (tr_pc),
        .tr_instr       (tr_instr),
        .tr_rd_we       (tr_rd_we),
        .tr_rd          (tr_rd),
        .tr_wdata       (tr_wdata),
        .tr_flags       (tr_flags),
        .tr_zn_we       (tr_zn_we),
        .tr_z           (tr_z),
        .tr_n           (tr_n),
        .tr_c_we        (tr_c_we),
        .tr_c           (tr_c),
        .tr_taken       (tr_taken),
        .tr_fault       (tr_fault),
        .tr_fault_cause (tr_fault_cause),
        .tr_mem_addr    (tr_mem_addr),
        .tr_ld_valid    (tr_ld_valid),
        .tr_ld_thread   (tr_ld_thread),
        .tr_ld_rd       (tr_ld_rd),
        .tr_ld_data     (tr_ld_data)
    );

    // STAGE B: pin mapping (replaces the trace hash). The uo pads cannot be read, so their inputs are 0. The trace outputs
    // are no longer used on the chip and are removed by synthesis.
    // ------------------------------------------------------------------------------
    assign pad_in  = {uio_in, 8'h00, ui_in};
    assign uo_out  = {pad_out[PIN_UO_HI:PIN_UO_LO+1], ld_active ? ld_error : pad_out[LDR_PIN_ERR]};
    assign uio_out = pad_out[PIN_UIO_HI:PIN_UIO_LO];
    assign uio_oe  = pad_oe[PIN_UIO_HI:PIN_UIO_LO];
    // ------------------------------------------------------------------------------

    // inputs not used
    wire _unused = &{ena, 1'b0};

endmodule
