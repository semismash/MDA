# I-O Interface
Given below is the I/O interface design for MDA. Anything that is not final is marked (TENTATIVE).

- **Pins** - MDA has 24 general purpose I/O pins (`#0-#23`), shared by all threads. Protocols are implemented in firmware, there is no dedicated UART, SPI or I2C hardware.
    - The pins come in the three Tiny Tapeout groups, and a pin can only be given a role that its group is capable of. A role that a pin cannot do is an I/O fault.
    - (TENTATIVE) The assumed mapping of pin numbers to groups, to be confirmed against the template -

|Pins|Group|Capability|Notes|
|---|---|---|---|
|`#0-#7`|`ui`|Input only|Can be read and watched, never driven|
|`#8-#15`|`uo`|Output only|Drive 0 when their output source is off, as they cannot float|
|`#16-#23`|`uio`|Bidirectional|Needed for open-drain (e.g. I2C SDA and SCL), and for any pin that is both read and driven|

- **Pin ownership** - Every pin always belongs to exactly one thread, there are no unowned (orphan) pins. The owner is the only thread that can configure, drive or watch the pin.
    - At reset, pin `n` belongs to thread `n mod 3`, so every thread gets a mix of input, output and bidirectional pins (and at least 2 bidirectional pins, enough for one I2C bus each, without any transfer).

|Thread|Default pins|
|---|---|
|0|0, 3, 6, 9, 12, 15, 18, 21|
|1|1, 4, 7, 10, 13, 16, 19, 22|
|2|2, 5, 8, 11, 14, 17, 20, 23|

- Ownership rules -
    - Ownership is changed only by the current owner, using `cfg` on the pin (the value carries the new owner, as the next or previous thread relative to the current owner). A thread cannot take a pin from another thread, `cfg` on a pin that is not owned is a fault.
    - A transfer resets the pin to idle - output source off, roles cleared, watcher off, event bit cleared - so the new owner starts clean and no old events leak across. A `cfg` that transfers a pin does only that, the other fields of its value are ignored. A transfer of a pin that is bound to a busy shift engine is a fault.
    - Reading the level of a pin using `rpin` is read-only and needs no ownership. Everything else (driving, event reads, watching, roles) needs it.
    - Ownership state is 2 bits per pin, 24 pins.
- **Pin configuration** - Each pin has a static configuration, set by its owner using `cfg` (target `PIN`) with a packed value in a register. There is no arbitration between sources, as the source of every output pin is selected statically.

|Field|Options| Meaning                                                                                                                                     |
|---|---|---|
|Pin|`#0-#23`| The pin that is being configured                                                                                                            |
|New owner|Keep, next or previous thread| Transfers ownership, relative to the owner (see above)                                                                                      |
|Output source|Off, direct, engine data, engine clock| What drives the pin. `direct` means `wpin`                                                                                                  |
|Input roles|Engine data-in, engine clock-in, gate| What the pin feeds. A pin can have an input role and an output source together (e.g. I2C SDA)                                               |
|Output invert|On or off| Inverts the value driven onto the pin, so that two pins fed from the same source form a complementary pair (decision N26). The order of the inversion and the open-drain release is to be fixed in the RTL (TENTATIVE) |
|Open-drain|On or off| When on, driving 1 releases the pin instead of driving it high (for I2C)                                                                    |
|Watcher mode|`000`-`111`| Pin event detection, see [`Events.md`](Events.md)                                                                                           |
|Idle level|0 or 1| What the pin drives from the engine while no transfer is running (e.g. high for UART TX). For the clock output pin it is the clock polarity |

- The **gate** input role makes the engine shift only while the gate pin is asserted (e.g. chip select for an SPI slave), so the frame starts and aborts cleanly. The gate is fixed active-low, so it is asserted while the pin is low.
- **Input synchronization** - Every input pin goes through a 2 flip-flop synchronizer followed by a "previous sample" flop. These are shared by all threads, and are used by `rpin`, the shift engines and the pin watchers (see [`Events.md`](Events.md)).
- **Direct access** - `rpin` reads from a pin directly into a register, and `wpin` writes a register directly to a pin. Each such access takes place in the thread's slot, so the timing is quantized to the 3-cycle slot rotation.
    - `wpin rs1, #pin` - Writes bit 0 of `rs1` to the pin (with open-drain on, 1 means release). The pin must be owned by the thread and have the output source `direct`, otherwise it is a fault.
    - `rpin rd, #pin, mode` - Reads from a pin, or from the pin event bits, depending on the mode -

|Mode|Returns|Needs ownership|
|---|---|---|
|LEVEL|The synchronized level of the pin (about 2-3 cycles old)|No|
|EVENT|The pin's event bit|Yes|
|EVENT+CLEAR|The pin's event bit, then clears it|Yes|
|PENDING|A mask of the event bits of all pins owned by the thread (bit `n` is pin `n`)|n/a|
|PENDING+CLEAR|The same mask, then clears exactly the bits that were read|n/a|

- The PENDING modes do not use the pin field. Three mode codes are spare. A mode that reads all 24 levels at once is a possible use for one of them (TENTATIVE).
- **ISR and OSR** - Each thread has its own input shift register (ISR) and output shift register (OSR), 32 bits wide like the word.
    - `pull rd, #shift` moves the ISR data into a register, and `push rs1, #shift` moves register data into the OSR. The shift amount uses the idle ALU shifter to align the data, e.g. LSB-first data of `n` bits lands in the top of the ISR, and `pull` with a shift of `32 - n` aligns it.
    - `pull` shifts the ISR right by the amount, and `push` shifts left. `pull` clears `ISR_RDY`, and `push` clears `OSR_EMPTY`.
- **Shift engines** - Each thread has one shift engine (TENTATIVE, see below). `inp #count` and `outp #count` start a transfer of `count` bits (1 to 32) instead of moving a single bit per instruction. The pins the engine uses are configured beforehand using `cfg`, so the instructions only carry a count.
    - The engine samples (`inp`) or drives (`outp`) one bit every DIV clock cycles. It runs on the raw clock, independent of the thread's slot, so the bit timing is cycle-exact. Only the start of a transfer is aligned to the thread's slot, by a fixed delay.
    - The first sample of an input transfer happens DIV cycles after the launch. This is fixed, there is no configurable offset. For a UART receiver, launching at the middle of the start bit puts the first sample in the middle of the first data bit. In the divider-paced modes (no clock-in role), the sample strobe and the completion of the transfer are delayed by the 2 cycles of the input synchronizer, so that the bit sampled is the value that was on the pad at the nominal instant, and the completion flag is set 2 cycles later (decision N15). In the modes paced by a clock-in pin, the clock and the data pass through the same synchronizer and stay aligned, so no compensation is applied. The delay is a build parameter of the engine (`SAMPLE_COMP`, 0 or 2 cycles), set to 2.
    - The instruction returns immediately, and the thread can do other work. When the transfer finishes, `ISR_RDY` (`inp`) or `OSR_EMPTY` (`outp`) is set. Completion means the end of the `n`-th bit period, not the moment of the last sample.
    - Pacing comes from the pin roles. With no clock-in role the engine is paced by the divider (UART, SPI master). With a clock-in role, it is paced by that pin (SPI slave, I2C slave).
    - In duplex mode, either `inp` or `outp` starts one transfer that shifts both registers, and completion sets both flags.
    - In clock-out mode, DIV is the half-period of the clock, so the clock pin toggles every DIV cycles.
    - When an output transfer is armed, the first bit is driven on the pin at the launch (so, for example, an SPI slave has its first bit ready before the first clock edge).
    - Launching `inp` while `ISR_RDY` is set clears it and sets `OVR`. A word that finishes before the previous one was pulled overwrites it and sets `OVR`.
    - Launching a transfer while the engine is busy, or with no engine pins configured, is a fault (`ERR`).
    - Launching a transfer with the OSR empty (`OSR_EMPTY` set) is not a fault. The engine shifts out whatever the OSR holds, so a duplex transfer used only to receive needs no dummy `push`.
    - The engine can be stopped at any time using the abort target of `cfg`, e.g. when an SPI slave sees chip select rise in the middle of a frame.
    - DIV is a 16-bit per-thread divisor, set using `cfg`. Putting the divisor in the `inp` and `outp` instructions directly was considered, but there is no room for it.
    - With the engine, the per-bit instruction budget of a protocol disappears for shifting, the budget becomes the number of instructions between word transfers.
    - There is a gap of about 4 to 8 slots between consecutive words (measured at 11 to 13 cycles between UART frames and 23 cycles between SPI bytes), as the thread has to `pull` or `push` and relaunch. Continuous streams are therefore sent as frames of up to 32 bits per engine run. A shadow ISR/OSR with a continuous-run mode (`ENG_CTL[3]`) removes the gap (decision N25). It adds about 192 flops, is built after the basic engine simulates, and is dropped if Stage B is not simulating by the decision gate.
    - (TENTATIVE) There is only one engine per thread, for both directions. A full duplex UART (receiving and sending at independent timing) therefore needs two threads. A second engine per thread would remove this, at an area cost.
- **Clock output** - A pin whose output source is `engine clock` is toggled by the engine, so a whole word can be clocked out with no software involvement (e.g. SPI). The polarity is the idle level of the clock pin, and the phase comes from the engine configuration. (TENTATIVE) Its area cost is to be confirmed with synthesis, it is the first feature to cut if area gets tight.
- **Line coding** - (TENTATIVE, built after the shadow ISR/OSR, decision N27) The engine can encode the transmitted bits itself, selected by `ENG_CTL`. Manchester: each bit becomes two half-bits, the data XOR the half-bit clock, so DIV is the half-bit time. NRZI: a transition for a 0 and no transition for a 1 (the USB convention). Bit stuffing (a 0 inserted after six consecutive 1s) is built only if tier C is confirmed at the decision gate. Stuffing makes the transfer length depend on the data, which is still deterministic, but `count` then counts data bits and the receive side has to remove the stuffed bits. None of these includes CRC generation or receive-side clock recovery.
- **Open-drain** - For I2C, a pin with open-drain on only ever pulls low or releases. A pin that is released can still be read, so the thread can see another device holding the line (clock stretching).
- **Configuration** - `cfg #target, rs1` writes configuration to the issuing thread's own pins, engine or timer, with the value in `rs1`. It takes effect at the thread's next slot. It never touches another thread's resources.

|Target|Value in `rs1`| Effect                                                                                     |
| ----------- | -------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
|`PIN`|Pin, new owner, output source, input roles, open-drain, idle level, watcher mode| Full configuration of an owned pin. Clears the pin's event bit                             |
|`WATCH`|Pin, watcher mode| Watcher only, on an owned pin. Clears the event bit, so it is the cheap way to re-arm      |
|`ENG_DIV`|16-bit divisor| Sets the sample interval or clock-out half-period. The engine must be idle                 |
|`ENG_CTL`|Bit order, duplex, clock phase, streaming and line coding| Sets the engine mode. The engine must be idle                                              |
|`ENG_ABORT`|Ignored| Stops the engine, discards partial input, sets no completion flag, and marks the OSR empty |
|`TMR`|32-bit count (0 disarms)| Starts or disarms the timer. Clears `TMR` (see [`Events.md`](Events.md))                   |

- **Packing of the `cfg` value** - Bits that are not listed are reserved and must be 0, and a reserved code is not allowed, otherwise the `cfg` is a bad `cfg` (see [`Events.md`](Events.md)). The pin and the watcher mode sit in the same bits in `PIN` and `WATCH`, and a `WATCH` value fits in a single `lbi`.

|Target|Bits|
|---|---|
|`PIN`|`[4:0]` pin, `[7:5]` watcher mode, `[9:8]` output source (`00` off, `01` direct, `10` engine data, `11` engine clock), `[10]` data-in role, `[11]` clock-in role, `[12]` gate role, `[13]` open-drain, `[14]` idle level, `[16:15]` owner (`00` keep, `01` next thread, `10` previous thread, `11` reserved), `[17]` output invert|
|`WATCH`|`[4:0]` pin, `[7:5]` watcher mode|
|`ENG_DIV`|`[15:0]` divisor|
|`ENG_CTL`|`[0]` bit order (0 is LSB first), `[1]` duplex, `[2]` clock phase, `[3]` continuous mode (shadow ISR/OSR), `[4]` Manchester coding, `[5]` NRZI coding (position TENTATIVE), `[6]` bit stuffing (position TENTATIVE, built only if tier C is confirmed). Bits `[6:3]` must be 0 until the hardware for them exists, otherwise the `cfg` is a bad `cfg`|
|`ENG_ABORT`|Ignored|
|`TMR`|`[31:0]` count|

- `cfg` changes how the hardware behaves, never what it reports, with two exceptions. Re-arming something clears its own flag (so events from before arming are never seen), and `ENG_ABORT` and `TMR` start or stop something instead of just configuring it.
- A faulting `cfg` has no effect, and sets `ERR` with cause `10` (see [`Events.md`](Events.md)).
- **Shared pins** - Two threads can never drive the same pin, as a pin has exactly one owner and a static output source. A thread that wants a pin owned by another thread has to ask the owner to transfer it, e.g. by using a doorbell and shared memory.
- **Firmware loading** - A small hardware loader (see [`Core Components.md`](Core%20Components.md)) uses four fixed pins while the threads are held: SCLK, MOSI and CS_N on `#0` to `#2` (inputs, so they pass through the shared synchronizers) and an error output on `#8`. It is a plain SPI slave (mode 0, MSB first, CS_N active low), decision N21. After loading, those pins are normal pins, owned by their default owners, and anything wired to them sees the loader traffic while the load runs.
- **Timing and behaviour assumptions (A1 to A12)** - The points below are where the specification was silent when the cycle-level model was written. They are documented here as the intended behaviour (decision N16), and each is to be confirmed or changed by the reference model and the RTL. A change is recorded in the decision log.

|#|Assumption|Why it matters|
|---|---|---|
|A1|An instruction executed at cycle t affects the pins and launches the engine at cycle t+1|The fixed delay between an instruction and its effect on the pins. The UART receiver alignment depends on it|
|A2|The level read by `rpin` is the pad value 2 cycles earlier. A watcher event is visible 3 cycles after the pad edge|Gives the 6-8 cycle wake up|
|A3|`dl N` resumes at the first slot at or after N cycles, and never sooner than the next slot|Delays of 0 to 2 cycles take one slot|
|A4|Superseded by decision N15: in the divider-paced modes the engine delays its sample strobe by 2 cycles|See the shift engine section|
|A5|Master clock phase 1: data changes on the leading edge and is sampled on the trailing edge|Not exercised by firmware yet. The behaviour of the `ENG_CTL` phase bit is still to be defined|
|A6|Slave mode: the idle-level bit of the clock-in pin is the clock polarity. Only phase 0 is modelled, I2C (polarity 1, phase 1) is not|Needed before any engine-based I2C slave|
|A7|If the gate deasserts during a transfer, the engine ignores clock edges until `ENG_ABORT`|Firmware has to abort explicitly|
|A8|A pin driven directly starts at its idle level|Otherwise a chip select glitches low between `cfg` and the first `wpin`|
|A9|A slave transfer completes at the n-th trailing edge, detected 2 cycles late, with the flag visible a cycle later|Completion timing of the slave modes|
|A10|The ISR is cleared at `inp` launch, and the OSR is shifted by the engine|Defines what `pull` and `push` see|
|A11|`uo` pins cannot be tri-stated, so an engine-driven MISO on a `uo` pin drives while CS is high|Shared SPI buses (an engine-driven `uio` pin whose output enable follows the gate would change this)|
|A12|`rpin` with the level mode works on a `uio` pin that is driven open-drain|I2C needs it|