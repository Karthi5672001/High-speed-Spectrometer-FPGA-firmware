-------------------------------------------------------------------------------
-- FILE: 11_spectrometer_top.vhd
--
-- PURPOSE:
--   Top-level module for the Artix-7 spectrometer firmware.
--
-- ROLE IN THE FIRMWARE:
--
--   This module connects all major firmware blocks:
--
--       12 MHz board clock
--               |
--               v
--       Clocking Wizard
--          |          |
--       10 MHz      60 MHz
--          |          |
--          |          +--> Frame transmitter
--          |          +--> Spectrum UART transmitter
--          |          +--> Spectrum RAM read port
--          |
--          +--> Command UART receiver
--          +--> Command decoder
--          +--> Command controller (via command_cdc)
--          +--> Acquisition scheduler
--          +--> Detector integration controller
--
--   Command path (all on the 60 MHz fast clock until the CDC):
--
--       RX_USB -> uart_rx (1 Mbaud, 60 clocks/bit)
--              -> command_decoder -> command_cdc -> command_controller (10 MHz)
--
--   Spectrum path (60 MHz fast clock):
--
--       Python command
--           |
--           v
--       RX_USB
--           |
--           v
--       uart_rx
--           |
--           v
--       command_decoder (60 MHz)
--           |
--           v
--       command_cdc (60 MHz -> 10 MHz mailbox)
--           |
--           v
--       command_controller (10 MHz)
--           |
--           v
--       acquisition scheduler
--           |
--           v
--       detector_capture
--           |
--           v
--       dual-port spectrum RAM
--           |
--           v
--       frame_transmitter
--           |
--           v
--       uart_tx (6 Mbaud, 10 clocks/bit)
--           |
--           v
--       TX_USB
--           |
--           v
--       Python frame decoder
--
-- CLOCK DOMAINS:
--
--   sys_clk:
--       10 MHz command, scheduling, and detector-control clock.
--
--   fast_clk:
--       60 MHz spectrum-RAM read and UART-transmission clock.
--
--   GPIO36:
--       External 5 MHz detector/data clock used for ADC capture and RAM writes.
--
-- RESET:
--
--   Reset is asserted while the Clocking Wizard is not locked:
--
--       pll_reset <= not pll_locked;
--
--   reset_sync creates a separately synchronized reset for the 10 MHz and
--   60 MHz domains.
--
-- FRAME RATE:
--
--   The scheduler uses TARGET_FRAME_PERIOD_CYCLES (5,555 cycles at
--   10 MHz) to limit acquisition starts to 1800 spectra per second
--   (frame interval approximately 0.556 ms).
--
-- PING-PONG BUFFERING (1800 spectra/s version):
--
--   Two spectrum RAMs form a ping-pong pair. Detector capture fills one
--   buffer while the frame transmitter sends the other, so capture and
--   transmission overlap. A small buffer manager in the acquisition
--   scheduler tracks per-buffer ready/active flags, snapshots per-buffer
--   metadata at capture completion, and starts transmission when a buffer
--   is ready and the transmitter is idle. At 6 Mbaud a 600-byte frame
--   occupies the transmitter for about 0.5 ms; with a 0.556 ms frame
--   period this sustains 1800 spectra/s at normal integration times
--   (capture of the next frame, about 0.28 ms at 200 us integration,
--   fits underneath the transmission of the previous one).
--
-- UART HANDSHAKE:
--
--   frame_tx_ready prevents frame_transmitter from advancing twice before
--   uart_tx registers the current byte:
--
--       frame_tx_ready <= tx_ready and not tx_valid;
--
--   This correction prevents the alternate-byte loss observed in laboratory
--   testing.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

use work.hardware_config.all;
use work.protocol_types.all;

entity spectrometer_top is
    port (
        GCLK, RX_USB : in std_logic;
        TX_USB       : out std_logic;

        GPIO1, GPIO21, GPIO22 : out std_logic;

        GPIO3, GPIO4, GPIO5, GPIO6, GPIO7, GPIO8 :
            in std_logic;

        GPIO9, GPIO10, GPIO11, GPIO12, GPIO13, GPIO14 :
            in std_logic;

        GPIO36 : in std_logic;

        LD0_R, LD0_G, LD0_B, LD1, LD2 :
            out std_logic
    );
end entity spectrometer_top;

architecture rtl of spectrometer_top is
    component pll is
        port (
            clk_out1 : out std_logic;
            clk_out2 : out std_logic;
            locked   : out std_logic;
            reset    : in  std_logic;
            clk_in1  : in  std_logic
        );
    end component;

    component blk_mem_gen_0 is
        port (
            clka  : in  std_logic;
            ena   : in  std_logic;
            wea   : in  std_logic_vector(0 downto 0);
            addra : in  std_logic_vector(8 downto 0);
            dina  : in  std_logic_vector(15 downto 0);
            douta : out std_logic_vector(15 downto 0);

            clkb  : in  std_logic;
            enb   : in  std_logic;
            web   : in  std_logic_vector(0 downto 0);
            addrb : in  std_logic_vector(8 downto 0);
            dinb  : in  std_logic_vector(15 downto 0);
            doutb : out std_logic_vector(15 downto 0)
        );
    end component;

    component blk_mem_gen_1 is
        port (
            clka  : in  std_logic;
            ena   : in  std_logic;
            wea   : in  std_logic_vector(0 downto 0);
            addra : in  std_logic_vector(8 downto 0);
            dina  : in  std_logic_vector(15 downto 0);
            douta : out std_logic_vector(15 downto 0);

            clkb  : in  std_logic;
            enb   : in  std_logic;
            web   : in  std_logic_vector(0 downto 0);
            addrb : in  std_logic_vector(8 downto 0);
            dinb  : in  std_logic_vector(15 downto 0);
            doutb : out std_logic_vector(15 downto 0)
        );
    end component;

    -- Index (0/1) of a ping-pong buffer select.
    function buf_index(sel : std_logic) return natural is
    begin
        if sel = '1' then
            return 1;
        else
            return 0;
        end if;
    end function buf_index;

    signal sys_clk, fast_clk, pll_locked :
        std_logic;

    signal pll_reset, sys_reset, fast_reset :
        std_logic;

    signal rx_byte_fast :
        std_logic_vector(7 downto 0);

    signal rx_valid_fast, rx_error_fast :
        std_logic;

    signal command_fast, command_sys :
        command_type := COMMAND_IDLE;

    signal command_cdc_ready :
        std_logic;

    signal run_enable, single_request, command_pulse :
        std_logic;

    signal integration_counts, command_count :
        unsigned(31 downto 0);

    signal test_mode :
        std_logic_vector(1 downto 0);

    type meta32_array_type is
        array (0 to 1) of unsigned(31 downto 0);

    -- Per-buffer metadata snapshots (sys domain), written at capture done.
    signal buf_integration_counts :
        meta32_array_type := (others => (others => '0'));

    signal buf_command_counts :
        meta32_array_type := (others => (others => '0'));

    -- Metadata of the buffer being transmitted (muxed in the fast domain
    -- by tx_sel_sync; stable for the whole frame, snapshotted by
    -- frame_transmitter at frame start as before).
    signal frame_integration_counts :
        unsigned(31 downto 0);

    signal frame_command_count :
        unsigned(31 downto 0);

    -- Ping-pong buffer management (sys domain).
    signal capture_sel :
        std_logic := '0';

    -- capture_sel synchronized into the detector (GPIO36) clock domain
    -- for the RAM write-enable demux. capture_sel is quasi-static: it
    -- changes only after a capture completes (ram_we = '0'), and the
    -- next capture's first write is at least one integration time
    -- (â‰¥10 us = 50 detector clocks) later, so the synchronized select
    -- has long settled before it is ever used.
    signal capture_sel_data_meta :
        std_logic := '0';

    signal capture_sel_data_sync :
        std_logic := '0';

    signal tx_sel_sys :
        std_logic := '0';

    signal buf_ready :
        std_logic_vector(1 downto 0) := "00";

    signal buf_tx_active :
        std_logic_vector(1 downto 0) := "00";

    -- Transmit-buffer select synchronized into the fast domain.
    signal tx_sel_meta :
        std_logic := '0';

    signal tx_sel_sync :
        std_logic := '0';

    -- Frame-transmitter completion, toggled in the fast domain and
    -- synchronized back into the sys domain.
    signal frame_done_pulse_fast :
        std_logic;

    signal frame_done_toggle_fast :
        std_logic := '0';

    signal frame_done_meta :
        std_logic := '0';

    signal frame_done_sync :
        std_logic := '0';

    signal frame_done_previous :
        std_logic := '0';

    signal capture_start :
        std_logic := '0';

    signal capture_busy, capture_done :
        std_logic;

    signal single_pending :
        std_logic := '0';

    signal run_enable_previous :
        std_logic := '0';

    signal frame_start :
        std_logic := '0';

    signal frame_busy :
        std_logic;

    signal frame_request_toggle_sys :
        std_logic := '0';

    signal frame_request_meta :
        std_logic := '0';

    signal frame_request_sync :
        std_logic := '0';

    signal frame_request_previous :
        std_logic := '0';

    signal frame_busy_meta :
        std_logic := '0';

    signal frame_busy_sys :
        std_logic := '0';

    signal frame_period :
        natural range 0 to TARGET_FRAME_PERIOD_CYCLES := 0;

    signal adc_bus :
        std_logic_vector(11 downto 0);

    signal ram_write_enable :
        std_logic;

    signal ram_write_enable_vector :
        std_logic_vector(0 downto 0);

    signal ram_write_enable_vector_1 :
        std_logic_vector(0 downto 0);

    signal ram_write_address, ram_read_address :
        std_logic_vector(8 downto 0);

    signal ram_write_data, ram_read_data :
        std_logic_vector(15 downto 0);

    signal ram_read_data_0, ram_read_data_1 :
        std_logic_vector(15 downto 0);

    signal tx_byte :
        std_logic_vector(7 downto 0);

    signal tx_valid, tx_ready, frame_tx_ready :
        std_logic;

    signal command_seen, run_seen, capture_done_seen, tx_seen :
        std_logic := '0';

    attribute ASYNC_REG : string;

    attribute ASYNC_REG of frame_request_meta :
        signal is "TRUE";

    attribute ASYNC_REG of frame_request_sync :
        signal is "TRUE";

    attribute ASYNC_REG of frame_busy_meta :
        signal is "TRUE";

    attribute ASYNC_REG of frame_busy_sys :
        signal is "TRUE";

    attribute ASYNC_REG of tx_sel_meta :
        signal is "TRUE";

    attribute ASYNC_REG of tx_sel_sync :
        signal is "TRUE";

    attribute ASYNC_REG of frame_done_meta :
        signal is "TRUE";

    attribute ASYNC_REG of frame_done_sync :
        signal is "TRUE";

    attribute ASYNC_REG of capture_sel_data_meta :
        signal is "TRUE";

    attribute ASYNC_REG of capture_sel_data_sync :
        signal is "TRUE";
begin
    assert FAST_CLOCK_HZ mod COMMAND_BAUD = 0
        report "COMMAND_BAUD must divide FAST_CLOCK_HZ"
        severity failure;

    -- Spectrum divider exactness, including the fractional case used
    -- by the 8 Mbaud sibling version: (clocks/bit + frac) * baud must
    -- reproduce the fast clock exactly. Here 5 * 12 MHz = 60 MHz.
    assert (FAST_CLKS_PER_BIT * SPECTRUM_BIT_FRAC_DEN
            + SPECTRUM_BIT_FRAC_NUM) * SPECTRUM_BAUD
        = FAST_CLOCK_HZ * SPECTRUM_BIT_FRAC_DEN
        report "Spectrum fractional divider must be exact"
        severity failure;

    assert COMMAND_CLKS_PER_BIT = 60
        report "Unexpected command UART divisor"
        severity failure;

    assert FAST_CLKS_PER_BIT = 5
        report "Unexpected spectrum UART divisor"
        severity failure;

    frame_tx_ready <= tx_ready and not tx_valid;
    pll_reset      <= not pll_locked;

    -- Ping-pong demux/mux. The write demux uses capture_sel synchronized
    -- into the detector clock domain (see signal declaration); the read
    -- mux uses tx_sel_sync, stable throughout a frame transmission.
    ram_write_enable_vector(0)   <= ram_write_enable and not capture_sel_data_sync;
    ram_write_enable_vector_1(0) <= ram_write_enable and capture_sel_data_sync;

    ram_read_data <=
        ram_read_data_1 when tx_sel_sync = '1' else ram_read_data_0;

    frame_integration_counts <=
        buf_integration_counts(1) when tx_sel_sync = '1'
        else buf_integration_counts(0);

    frame_command_count <=
        buf_command_counts(1) when tx_sel_sync = '1'
        else buf_command_counts(0);

    -- Clocking Wizard: 12 MHz in, 10 MHz (sys) + 60 MHz (fast) out.
    U_PLL : pll
        port map (
            clk_out1 => sys_clk,
            clk_out2 => fast_clk,
            locked   => pll_locked,
            reset    => '0',
            clk_in1  => GCLK
        );

    -- Per-domain reset release (async assert, sync deassert).
    U_SYS_RESET : entity work.reset_sync
        port map (
            clock       => sys_clk,
            async_reset => pll_reset,
            reset_out   => sys_reset
        );

    U_FAST_RESET : entity work.reset_sync
        port map (
            clock       => fast_clk,
            async_reset => pll_reset,
            reset_out   => fast_reset
        );

    -- Command receiver: 1 Mbaud (60 clocks/bit) on the 60 MHz fast clock.
    U_UART_RX : entity work.uart_rx
        generic map (
            CLKS_PER_BIT => COMMAND_CLKS_PER_BIT
        )
        port map (
            clock         => fast_clk,
            reset         => fast_reset,
            rx            => RX_USB,
            data          => rx_byte_fast,
            valid         => rx_valid_fast,
            framing_error => rx_error_fast
        );

    -- Reconstruct 8-byte command packets (fast domain).
    U_COMMAND_DECODER : entity work.command_decoder
        generic map (
            TIMEOUT_CYCLES => FAST_CLOCK_HZ / 100
        )
        port map (
            clock       => fast_clk,
            reset       => fast_reset,
            byte_in     => rx_byte_fast,
            byte_valid  => rx_valid_fast,
            command_out => command_fast
        );

    -- Request/acknowledge mailbox: 60 MHz command -> 10 MHz sys domain.
    U_COMMAND_CDC : entity work.command_cdc
        port map (
            source_clock        => fast_clk,
            source_reset        => fast_reset,
            source_command      => command_fast,
            source_ready        => command_cdc_ready,
            destination_clock   => sys_clk,
            destination_reset   => sys_reset,
            destination_command => command_sys
        );

    -- Apply commands (10 MHz): run control, integration, test mode.
    U_COMMAND_CONTROLLER : entity work.command_controller
        port map (
            clock              => sys_clk,
            reset              => sys_reset,
            command_in         => command_sys,
            run_enable         => run_enable,
            single_request     => single_request,
            integration_counts => integration_counts,
            test_mode          => test_mode,
            accepted_count     => command_count,
            command_pulse      => command_pulse
        );

    -- ADC bit ordering: GPIO3 = D0 (LSB) .. GPIO14 = D11 (MSB).
    adc_bus <=
        GPIO14 & GPIO13 & GPIO12 & GPIO11 &
        GPIO10 & GPIO9  & GPIO8  & GPIO7  &
        GPIO6  & GPIO5  & GPIO4  & GPIO3;

    -- Detector/ADC interface and capture into the spectrum RAM write port.
    U_DETECTOR_CAPTURE : entity work.detector_capture
        port map (
            sys_clock         => sys_clk,
            sys_reset         => sys_reset,
            start             => capture_start,
            integration_counts => integration_counts,
            data_clock        => GPIO36,
            adc_data          => adc_bus,
            test_mode         => test_mode,
            dev_clock         => GPIO22,
            dev_start         => GPIO21,
            adc_clock         => GPIO1,
            busy              => capture_busy,
            done_pulse        => capture_done,
            ram_we            => ram_write_enable,
            ram_addr          => ram_write_address,
            ram_data          => ram_write_data
        );

    -- Ping-pong buffer 0 (Port A: detector writes; Port B: frame reads).
    U_SPECTRUM_RAM_0 : blk_mem_gen_0
        port map (
            clka  => GPIO36,
            ena   => '1',
            wea   => ram_write_enable_vector,
            addra => ram_write_address,
            dina  => ram_write_data,
            douta => open,

            clkb  => fast_clk,
            enb   => '1',
            web   => "0",
            addrb => ram_read_address,
            dinb  => x"0000",
            doutb => ram_read_data_0
        );

    -- Ping-pong buffer 1 (identical configuration).
    U_SPECTRUM_RAM_1 : blk_mem_gen_1
        port map (
            clka  => GPIO36,
            ena   => '1',
            wea   => ram_write_enable_vector_1,
            addra => ram_write_address,
            dina  => ram_write_data,
            douta => open,

            clkb  => fast_clk,
            enb   => '1',
            web   => "0",
            addrb => ram_read_address,
            dinb  => x"0000",
            doutb => ram_read_data_1
        );

    -- Build/transmit one 600-byte frame from the selected buffer.
    U_FRAME_TRANSMITTER : entity work.frame_transmitter
        port map (
            clock              => fast_clk,
            reset              => fast_reset,
            start              => frame_start,
            integration_counts => frame_integration_counts,
            command_count      => frame_command_count,
            busy               => frame_busy,
            done_pulse         => frame_done_pulse_fast,
            ram_addr           => ram_read_address,
            ram_data           => ram_read_data,
            tx_data            => tx_byte,
            tx_valid           => tx_valid,
            tx_ready           => frame_tx_ready
        );

    -- Spectrum transmitter on the 60 MHz fast clock (baud per version config).
    U_UART_TX : entity work.uart_tx
        generic map (
            CLKS_PER_BIT   => FAST_CLKS_PER_BIT,
            BIT_FRAC_NUM   => SPECTRUM_BIT_FRAC_NUM,
            BIT_FRAC_DEN   => SPECTRUM_BIT_FRAC_DEN
        )
        port map (
            clock => fast_clk,
            reset => fast_reset,
            data  => tx_byte,
            valid => tx_valid,
            ready => tx_ready,
            tx    => TX_USB
        );

    ACQUISITION_SCHEDULER : process(sys_clk)
        variable ready_v  : std_logic_vector(1 downto 0);
        variable active_v : std_logic_vector(1 downto 0);
        variable capsel_v : std_logic;
        variable txsel_v  : std_logic;
    begin
        if rising_edge(sys_clk) then
            capture_start <= '0';

            frame_busy_meta <= frame_busy;
            frame_busy_sys  <= frame_busy_meta;

            if sys_reset = '1' then
                -- Delay the first acquisition by one 1800 spectra/s period.
                frame_period <= 0;

                frame_request_toggle_sys <= '0';
                single_pending          <= '0';
                run_enable_previous     <= '0';

                capture_sel    <= '0';
                tx_sel_sys     <= '0';
                buf_ready      <= "00";
                buf_tx_active  <= "00";

                frame_done_meta     <= '0';
                frame_done_sync     <= '0';
                frame_done_previous <= '0';

                buf_integration_counts <=
                    (others => us_to_counts(DEFAULT_INTEGRATION_US));

                buf_command_counts <=
                    (others => (others => '0'));

                command_seen      <= '0';
                run_seen          <= '0';
                capture_done_seen <= '0';
            else
                run_enable_previous <= run_enable;

                frame_done_meta     <= frame_done_toggle_fast;
                frame_done_sync     <= frame_done_meta;
                frame_done_previous <= frame_done_sync;

                if command_pulse = '1' then
                    command_seen <= '1';
                end if;

                if run_enable = '1' then
                    run_seen <= '1';
                end if;

                -- Hold the frame-period counter at zero while nothing is
                -- armed (run_enable = '0' and single_pending = '0'). This
                -- guarantees that the first acquisition requested by the
                -- host waits a full frame period (about 0.556 ms at 1800
                -- spectra/s) before it starts, and its transmission begins
                -- a further capture time later. That is the window in
                -- which the host switches the serial port from 1 Mbaud to
                -- 6 Mbaud; in continuous mode the host recovers by sync
                -- search if the first frame is partly missed.
                if run_enable = '0' and single_pending = '0' then
                    frame_period <= 0;
                elsif frame_period < TARGET_FRAME_PERIOD_CYCLES then
                    frame_period <= frame_period + 1;
                end if;

                -- Request-triggered period resets. These assignments are
                -- placed after the ordinary increment above, so in this
                -- process they override that increment (last assignment
                -- wins):
                --
                --   * rising edge of continuous acquisition
                --     (run_enable = '1' and run_enable_previous = '0')
                --     restarts the frame period, giving the host a full
                --     period to switch baud after sending the start cmd;
                --   * a new single-frame request latches single_pending
                --     until the acquisition actually begins and likewise
                --     restarts the frame period.
                if run_enable = '1' and run_enable_previous = '0' then
                    frame_period <= 0;
                end if;

                if single_request = '1' then
                    single_pending <= '1';
                    frame_period   <= 0;
                end if;

                -- Start an acquisition only when armed, the detector
                -- capture is idle, the capture buffer is free (not
                -- holding a frame awaiting transmission and not being
                -- transmitted), and a full frame period has elapsed.
                -- Capture may now overlap transmission of the other
                -- buffer. The single_request / rising-edge guards
                -- prevent a same-cycle start that would use the
                -- pre-edge frame_period value and bypass the
                -- request-triggered reset above. single_pending is
                -- cleared here, when the acquisition begins, and nowhere
                -- else.
                if
                    (run_enable = '1' or single_pending = '1') and
                    single_request = '0' and
                    not (run_enable = '1' and
                         run_enable_previous = '0') and
                    capture_busy = '0' and
                    buf_ready(buf_index(capture_sel)) = '0' and
                    buf_tx_active(buf_index(capture_sel)) = '0' and
                    frame_period >= TARGET_FRAME_PERIOD_CYCLES
                then
                    capture_start  <= '1';
                    frame_period   <= 0;
                    single_pending <= '0';
                end if;

                ---------------------------------------------------------------
                -- Ping-pong buffer manager (variables hold next state).
                ---------------------------------------------------------------
                ready_v  := buf_ready;
                active_v := buf_tx_active;
                capsel_v := capture_sel;
                txsel_v  := tx_sel_sys;

                -- Frame transmission finished: release its buffer.
                if frame_done_sync /= frame_done_previous then
                    ready_v(buf_index(txsel_v))  := '0';
                    active_v(buf_index(txsel_v)) := '0';
                end if;

                -- Capture finished: publish the buffer with a metadata
                -- snapshot and advance the capture buffer.
                if capture_done = '1' then
                    capture_done_seen <= '1';

                    ready_v(buf_index(capsel_v)) := '1';

                    buf_integration_counts(buf_index(capsel_v)) <=
                        integration_counts;

                    buf_command_counts(buf_index(capsel_v)) <=
                        command_count;

                    capsel_v := not capsel_v;
                end if;

                -- Start transmission when the transmitter is idle and a
                -- buffer is ready. Prefer the current tx buffer; otherwise
                -- switch to the buffer that just became ready.
                if active_v = "00" and frame_busy_sys = '0' then
                    if ready_v(buf_index(txsel_v)) = '1' then
                        active_v(buf_index(txsel_v)) := '1';

                        frame_request_toggle_sys <=
                            not frame_request_toggle_sys;
                    elsif ready_v(buf_index(not txsel_v)) = '1' then
                        txsel_v := not txsel_v;

                        active_v(buf_index(txsel_v)) := '1';

                        frame_request_toggle_sys <=
                            not frame_request_toggle_sys;
                    end if;
                end if;

                buf_ready     <= ready_v;
                buf_tx_active <= active_v;
                capture_sel   <= capsel_v;
                tx_sel_sys    <= txsel_v;
            end if;
        end if;
    end process ACQUISITION_SCHEDULER;

    FRAME_REQUEST_CDC : process(fast_clk)
    begin
        if rising_edge(fast_clk) then
            frame_start <= '0';

            if fast_reset = '1' then
                frame_request_meta     <= '0';
                frame_request_sync     <= '0';
                frame_request_previous <= '0';
                tx_seen                <= '0';
                tx_sel_meta            <= '0';
                tx_sel_sync            <= '0';
                frame_done_toggle_fast <= '0';
            else
                if tx_valid = '1' then
                    tx_seen <= '1';
                end if;

                frame_request_meta     <= frame_request_toggle_sys;
                frame_request_sync     <= frame_request_meta;
                frame_request_previous <= frame_request_sync;

                -- Transmit-buffer select (quasi-static during a frame).
                tx_sel_meta <= tx_sel_sys;
                tx_sel_sync <= tx_sel_meta;

                if frame_done_pulse_fast = '1' then
                    frame_done_toggle_fast <=
                        not frame_done_toggle_fast;
                end if;

                if frame_request_sync /=
                   frame_request_previous
                then
                    frame_start <= '1';
                end if;
            end if;
        end if;
    end process FRAME_REQUEST_CDC;

    -- Synchronize the capture-buffer select into the detector clock
    -- domain for the RAM write-enable demux (see signal declaration).
    CAPTURE_SEL_SYNC : process(GPIO36)
    begin
        if rising_edge(GPIO36) then
            capture_sel_data_meta <= capture_sel;
            capture_sel_data_sync <= capture_sel_data_meta;
        end if;
    end process CAPTURE_SEL_SYNC;

    -- Verify polarity against the physical board/XDC.
    LD0_R <= tx_seen;
    LD0_G <= run_seen;
    LD0_B <= capture_done_seen;
    LD1   <= command_seen;
    LD2   <= capture_done_seen;
end architecture rtl;
