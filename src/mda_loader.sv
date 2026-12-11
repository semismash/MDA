import mda_pkg::*;

// STAGE B
// Firmware loader: an SPI slave (mode 0, MSB first, CS_N active low) on pins #0 SCLK, #1 MOSI, #2 CS_N, with a sticky error
// output on pin #8. It writes both memories and the three entry PCs, checks a CRC-16 and releases the threads (Core Components.md).
module mda_loader (
    // clock and reset
    input  logic         clk,
    input  logic         rst_n,
    // INPUTS: synchronized pin levels (through the shared pin synchronizers)
    input  logic         sclk,
    input  logic         mosi,
    input  logic         cs_n,
    // OUTPUTS:
    output logic         active,        // the loader owns pin #8 and the threads are held (until a valid GO)
    output logic         error,         // load error, the level of pin #8 while active
    output logic         go,            // one-cycle pulse: load the entry PCs and release the threads
    output PcAddr        entry_pc0,
    output PcAddr        entry_pc1,
    output PcAddr        entry_pc2,
    output logic         imem_we,
    output PcAddr        imem_addr,
    output Instruction   imem_data,
    output logic         dmem_we,
    output DmemWordAddr  dmem_addr,
    output Word          dmem_data
);

    // what the next halfword of the current command is
    localparam logic [3:0] LDR_CMD    = 4'd0;      // a command code (CS_N went low, or the previous command ended with CS_N high)
    localparam logic [3:0] LDR_OFFSET = 4'd1;      // WRITE_I / WRITE_D: offset
    localparam logic [3:0] LDR_COUNT  = 4'd2;      // WRITE_I / WRITE_D: count
    localparam logic [3:0] LDR_DATA_I = 4'd3;      // WRITE_I: an instruction halfword
    localparam logic [3:0] LDR_DATA_L = 4'd4;      // WRITE_D: the low half of a data word
    localparam logic [3:0] LDR_DATA_H = 4'd5;      // WRITE_D: the high half of a data word
    localparam logic [3:0] LDR_ENTRY  = 4'd6;      // ENTRY0-2: the start PC
    localparam logic [3:0] LDR_CHECK  = 4'd7;      // GO: the checksum
    localparam logic [3:0] LDR_END    = 4'd8;      // the command is complete, CS_N has to rise
    localparam logic [3:0] LDR_DONE   = 4'd9;      // loaded and released (until reset)
    localparam logic [3:0] LDR_ERROR  = 4'd10;     // load error (until reset)

    localparam logic [15:0] CRC_POLY = 16'h1021;    // CRC-16/CCITT-FALSE: initial value 0xFFFF, no reflection, no final XOR
    localparam int IMEM_LIMIT = IMEM_SIZE_HALFWORDS;      // memory size in words
    localparam int DMEM_LIMIT = DMEM_SIZE_WORDS;

    logic [3:0]  state_q;
    logic [1:0]  start_q;               // the synchronizers hold garbage for the first cycles after reset
    logic        sclk_prev_q;
    logic [15:0] shift_q;               // bits of the current halfword
    logic [3:0]  nbits_q;               // bits received of the current halfword
    logic [15:0] crc_q;
    logic        is_data_q;             // the current WRITE targets the data memory
    logic [1:0]  entry_idx_q;
    logic [2:0]  have_entry_q;
    logic [15:0] addr_q;                // memory word address of the next write
    logic [15:0] left_q;                // words left in the current WRITE
    logic [15:0] low_q;                 // low half of the data word being received
    PcAddr       entry_q [0:NUM_THREADS-1];
    logic        go_q;

    // a bit is taken on a rising edge of SCLK while CS_N is low. CS_N rising ends a command.
    logic started, running, bit_now, cs_rise, cs_low_q;
    assign started = (start_q == 2'd3);
    assign running = started & (state_q != LDR_DONE) & (state_q != LDR_ERROR);
    assign bit_now = running & ~cs_n & sclk & ~sclk_prev_q;
    assign cs_rise = running & cs_n & cs_low_q;

    logic [15:0] word;                  // the halfword completed by this bit
    logic        word_done;
    assign word      = {shift_q[14:0], mosi};
    assign word_done = bit_now & (nbits_q == 4'd15);

    logic [15:0] crc_next;
    assign crc_next = {crc_q[14:0], 1'b0} ^ ({16{crc_q[15] ^ mosi}} & CRC_POLY);

    // checks on a completed halfword
    logic [16:0] end_addr;
    logic        range_bad, cmd_bad, entry_bad;
    assign end_addr  = {1'b0, addr_q} + {1'b0, word};           // in LDR_COUNT: offset plus count
    assign range_bad = is_data_q ? ({15'd0, end_addr} > DMEM_LIMIT) : ({15'd0, end_addr} > IMEM_LIMIT);
    assign cmd_bad   = (word != LDR_CMD_WRITE_I) & (word != LDR_CMD_WRITE_D) & (word != LDR_CMD_ENTRY0)
                     & (word != LDR_CMD_ENTRY1) & (word != LDR_CMD_ENTRY2) & ((word != LDR_CMD_GO) | (have_entry_q != 3'b111));
    assign entry_bad = (word[15:IMEM_ADDR_WIDTH] != '0);       // the PC has to fit the instruction memory

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_q      <= LDR_CMD;
            start_q      <= 2'd0;
            sclk_prev_q  <= 1'b0;
            cs_low_q     <= 1'b0;
            nbits_q      <= 4'd0;
            crc_q        <= 16'hFFFF;
            have_entry_q <= 3'b000;
            go_q         <= 1'b0;
            shift_q      <= 16'd0;
            is_data_q    <= 1'b0;
            entry_idx_q  <= 2'd0;
            addr_q       <= 16'd0;
            left_q       <= 16'd0;
            low_q        <= 16'd0;
            for (int er_idx = 0; er_idx < NUM_THREADS; er_idx = er_idx + 1) entry_q[er_idx] <= '0;
        end else begin
            if (!started) start_q <= start_q + 2'd1;
            sclk_prev_q <= sclk;
            cs_low_q    <= started & ~cs_n;
            go_q        <= 1'b0;

            if (cs_rise) begin
                // CS_N may only rise on a halfword boundary, between commands
                nbits_q <= 4'd0;
                if ((nbits_q != 4'd0) || ((state_q != LDR_CMD) && (state_q != LDR_END))) state_q <= LDR_ERROR;
                else                                                                     state_q <= LDR_CMD;
            end else if (bit_now) begin
                nbits_q <= nbits_q + 4'd1;
                shift_q <= word;
                if (state_q != LDR_CHECK) crc_q <= crc_next;    // the checksum itself is not part of the CRC
                if (word_done) begin
                    case (state_q)
                        LDR_CMD: begin
                            if (cmd_bad)                         state_q <= LDR_ERROR;
                            else if (word == LDR_CMD_WRITE_I)    begin is_data_q <= 1'b0; state_q <= LDR_OFFSET; end
                            else if (word == LDR_CMD_WRITE_D)    begin is_data_q <= 1'b1; state_q <= LDR_OFFSET; end
                            else if (word == LDR_CMD_ENTRY0)     begin entry_idx_q <= 2'd0; state_q <= LDR_ENTRY; end
                            else if (word == LDR_CMD_ENTRY1)     begin entry_idx_q <= 2'd1; state_q <= LDR_ENTRY; end
                            else if (word == LDR_CMD_ENTRY2)     begin entry_idx_q <= 2'd2; state_q <= LDR_ENTRY; end
                            else                                 state_q <= LDR_CHECK;      // GO, with all three entries
                        end
                        LDR_OFFSET: begin
                            addr_q  <= word;
                            state_q <= LDR_COUNT;
                        end
                        LDR_COUNT: begin
                            left_q <= word;
                            if (range_bad)               state_q <= LDR_ERROR;
                            else if (word == 16'd0)      state_q <= LDR_END;
                            else if (is_data_q)          state_q <= LDR_DATA_L;
                            else                         state_q <= LDR_DATA_I;
                        end
                        LDR_DATA_I: begin
                            addr_q <= addr_q + 16'd1;
                            left_q <= left_q - 16'd1;
                            if (left_q == 16'd1) state_q <= LDR_END;
                        end
                        LDR_DATA_L: begin
                            low_q   <= word;
                            state_q <= LDR_DATA_H;
                        end
                        LDR_DATA_H: begin
                            addr_q <= addr_q + 16'd1;
                            left_q <= left_q - 16'd1;
                            state_q <= (left_q == 16'd1) ? LDR_END : LDR_DATA_L;
                        end
                        LDR_ENTRY: begin
                            if (entry_bad) begin
                                state_q <= LDR_ERROR;
                            end else begin
                                entry_q[entry_idx_q]      <= word[IMEM_ADDR_WIDTH-1:0];
                                have_entry_q[entry_idx_q] <= 1'b1;
                                state_q                   <= LDR_END;
                            end
                        end
                        LDR_CHECK: begin
                            if (word == crc_q) begin
                                state_q <= LDR_DONE;
                                go_q    <= 1'b1;
                            end else begin
                                state_q <= LDR_ERROR;
                            end
                        end
                        default: state_q <= LDR_ERROR;      // LDR_END: a halfword after the end of the command
                    endcase
                end
            end
        end
    end

    // memory writes, in the cycle after the halfword that completes them
    logic   wr_i_q, wr_d_q;
    logic [15:0] wr_addr_q, wr_word_q, wr_low_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_i_q <= 1'b0;
            wr_d_q <= 1'b0;
        end else begin
            wr_i_q <= word_done & running & ~cs_rise & (state_q == LDR_DATA_I);
            wr_d_q <= word_done & running & ~cs_rise & (state_q == LDR_DATA_H);
        end
    end
    always_ff @(posedge clk) begin
        wr_addr_q <= addr_q;
        wr_word_q <= word;
        wr_low_q  <= low_q;
    end

    assign active    = (state_q != LDR_DONE);
    assign error     = (state_q == LDR_ERROR);
    assign go        = go_q;
    assign entry_pc0 = entry_q[0];
    assign entry_pc1 = entry_q[1];
    assign entry_pc2 = entry_q[2];
    assign imem_we   = wr_i_q;
    assign imem_addr = wr_addr_q[IMEM_ADDR_WIDTH-1:0];
    assign imem_data = wr_word_q;
    assign dmem_we   = wr_d_q;
    assign dmem_addr = wr_addr_q[DMEM_ADDR_WIDTH-1:0];
    assign dmem_data = {wr_word_q, wr_low_q};

endmodule
