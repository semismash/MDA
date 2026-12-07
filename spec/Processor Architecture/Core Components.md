# Core Components
Given below are the core components of MDA. Most of this is tentative, and the area figures are rough estimates, to be checked using synthesis with the IHP sg13g2 library.

- **Threads and registers** - 3 threads, each with 8 GPRs (24 total), its own PC, local flags, ISR/OSR, a timer and a delay counter. There is no hardwired zero register.
- **Word width** - 32-bit data word, 16-bit instructions (locked). The register file is 768 flops, and the ISR/OSR (32 bits each, per thread) add 192 more. This allows 32-bit ISR/OSR, 32-bit timers, and a cheaper CRC32. Memory sizes are kept parametrizable.
- **ALU** - Add, logic operations, compares, and a barrel shifter. No hardware multiplier or divider (deliberate). The shifter is also used by `pull` and `push` for alignment.
- **Pipeline** - 3-stage IF/ID/EX barrel pipeline. Branches resolve in EX with no penalty, as the next instruction of the same thread is fetched 3 cycles later. An instruction followed by a suffix halfword (`lli`) takes two slots of its thread.
- **Memory** - Separate instruction and data memory, using single-port SRAM macros. A single shared macro would conflict, as the IF of one thread and the EX of another happen in the same cycle. The macro's 1-cycle read latency is hidden by the 3-cycle thread spacing.
    - The instruction memory is 16 bits wide. The PC is as wide as the instruction memory address, and wraps around, so there are no instruction fetch faults.
    - (TENTATIVE) The split between instruction and data memory, and their sizes, are decided later, based on the firmware size. Estimated sizes of the SRAM macros (from the Tiny Tapeout memory page) -

|Macro|Estimated area (tiles)|
|---|---|
|256x32|~1.6|
|512x32|~2.5|
|1024x32|~4.4|
|1024x16|~2.5|

- Measured in the Stage A flow (a 6x4 tile is 214.88 x 177.66 um, about 38,176 um2): the 1024x16 macro is 236.80 x 336.46 um (about 2.1 tiles) and the 256x32 macro is 416.64 x 118.78 um (about 1.3 tiles). The table above is the early estimate.
- **Event and I/O hardware** - 24 pins shared by all threads, each with a per-pin watcher (3-bit mode and an event bit) and an ownership field (2 bits), all behind a 2-flop synchronizer and a "previous sample" flop that are shared by all threads. Each thread has one shift engine (TENTATIVE) with a 16-bit divisor, and its own timer. The pin watchers have a qualified-edge mode (one AND gate per watcher, decision N22). A per-pin output-invert stage and a shadow ISR/OSR (about 192 more flops) are Stage B additions (decisions N26 and N25). See [`I-O Interface.md`](/I-O%20Interface.md) and [`Events.md`](Events.md).
- **Boot** - SRAM is volatile, so the chip starts empty and a hardware loader fills it. The loader is a small FSM (not a program), kept separate from the CPU, as it has to write the instruction memory, which a program cannot do, and it needs no arbitration as the threads are held in reset while it runs. It runs on the system clock, and is reset-triggered, so a reset reloads the firmware.
    - **Pins** - The loader uses four fixed pins, and nothing about the existing pin hardware changes. It reads three input pins through the normal 2-flop synchronizers (so SCLK is just a data input, with no second clock domain), and drives one output pin. All other output pins are idle while loading. After loading, the four pins become normal pins with their default owners (see `I-O Interface.md`). The pins are - SCLK `#0`, MOSI `#1` and CS_N `#2` (inputs, CS_N is active low), and load error `#8` (output). Decision N21.
    - **SCLK** - The host dictates the clock, as for any SPI slave (mode 0: idle low, data sampled on the rising edge). It has to be well below the system clock, as it is sampled by it. (TENTATIVE) System clock divided by 8, or slower.
    - **Protocol** - The loader is a plain SPI slave, so any SPI master can drive it (for example the RP2350 of the demo board, or the SPI controller of the Zenith FPGA host). Everything is sent in 16-bit units (halfwords), which matches the instruction width. Each halfword is sent as two bytes, high byte first, and the bits of a byte are sent MSB first, so the byte stream is the halfword stream in big-endian order. CS_N is low for the duration of one command, and high between commands.
    - The commands are -

|Command|Code (TENTATIVE)|Followed by|
|---|---|---|
|`WRITE_I`|`0xA55A`|Offset, count, then `count` instruction halfwords|
|`WRITE_D`|`0x5AA5`|Offset, count, then `count × 2` halfwords (low half first)|
|`ENTRY0`|`0xC33C`|Start PC of thread 0|
|`ENTRY1`|`0x3CC3`|Start PC of thread 1|
|`ENTRY2`|`0x9696`|Start PC of thread 2|
|`GO`|`0x6969`|Checksum|

- **Loader rules** -
    - The codes differ from each other, and from all-zeros and all-ones, in at least 8 bits, so noise cannot turn one valid command into another. Anything that is not an exact match is an error.
    - Offsets and counts are in units of the target memory's word (one halfword for instruction memory, two for data memory). The data memory can be written too, so constant tables can be loaded with the firmware.
    - An `ENTRY` record carries only the start PC of that thread. The upper bits of the PC halfword must be zero, as the PC is only as wide as the instruction memory. All three `ENTRY` records are mandatory, and there is no hardware mechanism to disable a thread (see `Threading.md`).
    - The loaded code is decoupled from the entry points. The entry records and the writes can come in any order before `GO`, the host tool sends the entry records first, then the whole program, then `GO`.
    - `GO` carries a CRC-16 of every byte received since reset (every halfword, high byte first), except the checksum itself. (TENTATIVE) CRC-16/CCITT-FALSE: polynomial 0x1021, initial value 0xFFFF, no reflection, no final XOR. A plain 16-bit sum is a cheaper alternative.
    - After a valid `GO`, the loader writes the PCs, hands the SRAM ports to the cores, and releases all three threads on the same cycle, a fixed number of cycles after the last bit of `GO`. (TENTATIVE) The number of cycles is fixed in the RTL and documented with the loader.
    - The loader sets the load error pin (active-high, low means OK) if it sees an unknown command code, an offset plus count past the end of the memory, a PC outside the instruction memory, CS_N rising off a 16-bit boundary or in the middle of a command, a bad checksum, or a `GO` without all three `ENTRY` records. The error is sticky until reset, and the threads are not released while it is set. The pin is low from reset until an error occurs, and it keeps its level between commands. The host checks the pin after `GO`.
    - The GPRs are not initialized by loading. All other state is reset (see `Threading.md`).
    - A load always starts from reset. A deselected design is powered down and loses its state, so the host loads again after every selection, and nothing is assumed to survive in either memory.
    - The assembler produces the images and the three entry PCs, and a host tool (also used by the testbench) packs them into commands, so the load path is exercised in every simulation.
- **Clock** - 50 MHz is the current target (Stage A closes timing at a 20 ns period, with +3.86 ns of slack at the slow corner). 60 MHz is under evaluation (item C1 of the system plan).
- **Area (estimates for a 6x4 Tiny Tapeout IHP design)** - 24 tiles of 214.88 um x 177.66 um each (the 6x4 die measures 1289.28 x 710.64 um, 0.916 mm2), and roughly 1K logic cells (about 320 flops) per tile. Roughly 24K logic cells nominal, 15-18K realistically. Stage A measured 10,452 standard cells (145,406 um2, 1,016 flops) plus the two SRAM macros (129,162 um2), which is 30.4% of the core. Stage B adds the pin, engine and loader logic.
    - 8x4 tiles (about 30% more area) are confirmed by the organizers for the CMOS5L shuttle. The repository is still set to 6x4, and memory sizes stay parametrizable.