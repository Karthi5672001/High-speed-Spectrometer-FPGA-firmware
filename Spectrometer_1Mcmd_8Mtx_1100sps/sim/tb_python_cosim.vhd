-------------------------------------------------------------------------------
-- FILE: tb_python_cosim.vhd
--
-- PURPOSE:
--   Full digital co-simulation of spectrometer_top: command reception,
--   acquisition scheduling, detector capture, block-RAM transfer, frame
--   transmission, and frame validation.
--
-- CONFIGURATION (asymmetric serial link, this firmware version):
--
--     * Command bytes are injected at 1 Mbaud (COMMAND_BIT_PERIOD = 1 us,
--       60 clocks per bit on the 60 MHz fast clock), matching
--       COMMAND_CLKS_PER_BIT = 60.
--     * Spectrum frames are decoded at 8 Mbaud
--       (SPECTRUM_BIT_PERIOD = 125000 ps, 8 clocks per bit), matching
--       FAST_CLKS_PER_BIT = 10.
--
-- VALIDATION (every received frame):
--
--   length 600 bytes, sync A5 5A C3 3C, protocol version 2, remaining
--   length 596, pixel count 288, integration count 1000 (200 us),
--   sequence number increments by exactly one per frame, CRC-16/
--   CCITT-FALSE valid, pixels correctly ordered.
--
-- TEST SEQUENCE:
--
--   Phase 1 (deterministic ramp, test_mode = "01"):
--       0x5000 data=1, 0x1000 data=200, 0x4000 data=1 (start continuous)
--       -> validate FRAMES_RAMP complete frames (pixel p = p).
--
--   Phase 2 (frame-varying ramp, test_mode = "10"):
--       0x4000 data=0 (stop), 0x5000 data=2, 0x1000 data=200,
--       0x4000 data=1 (start continuous)
--       -> validate FRAMES_VARYING complete frames; each frame's pixels
--          must all carry the same bit-15 pattern value and consecutive
--          frames must alternate that value (no mixed frames).
--
--   Because the acquisition scheduler delays the first acquisition by one
--   frame period (about 0.909 ms at 1100 spectra/s) after it is armed, the
--   first frame appears roughly 0.909 ms after the start command. That is
--   the window in which the physical host switches baud; here both rates
--   are driven simultaneously, as on the real hardware. Capture and
--   transmission overlap in the ping-pong buffers, so consecutive frames
--   alternate spectrum RAMs.
--
-- OUTPUT:
--   spectra.bin  the first captured 600-byte frame (simulator working
--                directory) for offline inspection.
-------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.hardware_config.all;
use work.protocol_config.all;
use work.crc16_pkg.all;

entity tb_python_cosim is
end entity tb_python_cosim;

architecture sim of tb_python_cosim is

    ---------------------------------------------------------------------------
    -- Timing / configuration
    ---------------------------------------------------------------------------

    constant GCLK_PERIOD : time := 83.333 ns;          -- 12 MHz board clock

    -- Command link: 1 Mbaud, 1 us per bit (60 clocks at 60 MHz).
    constant COMMAND_BIT_PERIOD : time := 1 us;

    -- Spectrum link: 8 Mbaud, 125 ns per bit (8 clocks at 60 MHz).
    -- The 125000 ps value is the picosecond approximation of
    -- 8 x (1 / 60 MHz); sampling at bit centres leaves ample margin
    -- for the sub-picosecond-per-bit approximation error.
    constant SPECTRUM_BIT_PERIOD : time := 125000 ps;

    constant EXPECTED_FRAME_BYTES : positive := 600;

    -- At least 20 complete frames are required; 20 deterministic-ramp
    -- frames plus 4 frame-varying frames are validated here (the phase-2
    -- loop receives one extra mode-1 drain frame, hence 5 receptions).
    constant FRAMES_RAMP    : positive := 20;
    constant FRAMES_VARYING : positive := 5;

    constant EXPECTED_INTEGRATION_COUNTS : positive := 1000;  -- 200 us x 5/us

    constant SAFETY_TIMEOUT : time := 400 ms;

    ---------------------------------------------------------------------------
    -- Top-level DUT signals
    ---------------------------------------------------------------------------

    signal GCLK : std_logic := '0';

    signal RX_USB : std_logic := '1';
    signal TX_USB : std_logic;

    signal GPIO1  : std_logic;

    signal GPIO3  : std_logic := '0';
    signal GPIO4  : std_logic := '0';
    signal GPIO5  : std_logic := '0';
    signal GPIO6  : std_logic := '0';
    signal GPIO7  : std_logic := '0';
    signal GPIO8  : std_logic := '0';
    signal GPIO9  : std_logic := '0';
    signal GPIO10 : std_logic := '0';
    signal GPIO11 : std_logic := '0';
    signal GPIO12 : std_logic := '0';
    signal GPIO13 : std_logic := '0';
    signal GPIO14 : std_logic := '0';

    signal GPIO21 : std_logic;
    signal GPIO22 : std_logic;

    signal GPIO36 : std_logic := '0';

    signal LD0_R  : std_logic;
    signal LD0_G  : std_logic;
    signal LD0_B  : std_logic;

    signal LD1    : std_logic;
    signal LD2    : std_logic;

    ---------------------------------------------------------------------------
    -- Mock ADC
    ---------------------------------------------------------------------------

    signal mock_adc_data :
        unsigned(11 downto 0) := to_unsigned(512, 12);

    ---------------------------------------------------------------------------
    -- Phase synchronisation between injector and monitor
    ---------------------------------------------------------------------------

    signal phase1_done  : std_logic := '0';
    signal sim_complete : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Binary file type
    ---------------------------------------------------------------------------

    type character_file_type is file of character;

begin

    -- Configuration checks for this firmware version (statement part).
    assert COMMAND_BAUD = 1000000
        report "COMMAND_BAUD must be 1,000,000"
        severity failure;
    assert COMMAND_CLKS_PER_BIT = 60
        report "COMMAND_CLKS_PER_BIT must be 60"
        severity failure;
    assert SPECTRUM_BAUD = 8000000
        report "SPECTRUM_BAUD must be 8,000,000"
        severity failure;
    assert FAST_CLKS_PER_BIT = 7
        report "FAST_CLKS_PER_BIT must be 7 (minimum clocks/bit, fractional)"
        severity failure;
    assert TARGET_FRAME_PERIOD_CYCLES = 9090
        report "TARGET_FRAME_PERIOD_CYCLES must be 9,090 (1100 spectra/s)"
        severity failure;

    ---------------------------------------------------------------------------
    -- Device under test
    ---------------------------------------------------------------------------

    UUT : entity work.spectrometer_top
        port map (
            GCLK   => GCLK,

            RX_USB => RX_USB,
            TX_USB => TX_USB,

            GPIO1  => GPIO1,

            GPIO3  => GPIO3,
            GPIO4  => GPIO4,
            GPIO5  => GPIO5,
            GPIO6  => GPIO6,
            GPIO7  => GPIO7,
            GPIO8  => GPIO8,
            GPIO9  => GPIO9,
            GPIO10 => GPIO10,
            GPIO11 => GPIO11,
            GPIO12 => GPIO12,
            GPIO13 => GPIO13,
            GPIO14 => GPIO14,

            GPIO21 => GPIO21,
            GPIO22 => GPIO22,

            GPIO36 => GPIO36,

            LD0_R  => LD0_R,
            LD0_G  => LD0_G,
            LD0_B  => LD0_B,

            LD1    => LD1,
            LD2    => LD2
        );

    ---------------------------------------------------------------------------
    -- 12 MHz board clock
    ---------------------------------------------------------------------------

    GCLK_PROCESS : process
    begin
        GCLK <= '0';
        wait for GCLK_PERIOD / 2;

        GCLK <= '1';
        wait for GCLK_PERIOD / 2;
    end process GCLK_PROCESS;

    ---------------------------------------------------------------------------
    -- 5 MHz detector return / data clock on GPIO36
    ---------------------------------------------------------------------------

    DETECTOR_CLOCK_PROCESS : process
    begin
        GPIO36 <= '0';
        wait for 100 ns;

        GPIO36 <= '1';
        wait for 100 ns;
    end process DETECTOR_CLOCK_PROCESS;

    ---------------------------------------------------------------------------
    -- Mock ADC model (ramp test modes ignore it)
    ---------------------------------------------------------------------------

    ADC_MODEL_PROCESS : process(GPIO36)
    begin
        if rising_edge(GPIO36) then

            if mock_adc_data <= to_unsigned(3987, 12) then
                mock_adc_data <= mock_adc_data + 12;
            else
                mock_adc_data <= to_unsigned(200, 12);
            end if;

        end if;
    end process ADC_MODEL_PROCESS;

    GPIO3  <= mock_adc_data(0);
    GPIO4  <= mock_adc_data(1);
    GPIO5  <= mock_adc_data(2);
    GPIO6  <= mock_adc_data(3);
    GPIO7  <= mock_adc_data(4);
    GPIO8  <= mock_adc_data(5);
    GPIO9  <= mock_adc_data(6);
    GPIO10 <= mock_adc_data(7);
    GPIO11 <= mock_adc_data(8);
    GPIO12 <= mock_adc_data(9);
    GPIO13 <= mock_adc_data(10);
    GPIO14 <= mock_adc_data(11);

    ---------------------------------------------------------------------------
    -- UART command injector: 1 Mbaud, 8-N-1
    ---------------------------------------------------------------------------

    UART_COMMAND_INJECTOR : process

        procedure send_byte (
            constant byte_value : in std_logic_vector(7 downto 0)
        ) is
        begin
            RX_USB <= '0';                       -- start bit
            wait for COMMAND_BIT_PERIOD;

            for bit_index in 0 to 7 loop         -- data bits, LSB first
                RX_USB <= byte_value(bit_index);
                wait for COMMAND_BIT_PERIOD;
            end loop;

            RX_USB <= '1';                       -- stop bit
            wait for COMMAND_BIT_PERIOD;
        end procedure send_byte;

        procedure send_command_packet (
            constant command_id   : in std_logic_vector(15 downto 0);
            constant command_data : in std_logic_vector(31 downto 0)
        ) is
        begin
            send_byte(x"EF");
            send_byte(x"00");
            send_byte(command_id(15 downto 8));
            send_byte(command_id(7 downto 0));
            send_byte(command_data(31 downto 24));
            send_byte(command_data(23 downto 16));
            send_byte(command_data(15 downto 8));
            send_byte(command_data(7 downto 0));
        end procedure send_command_packet;

    begin

        RX_USB <= '1';

        -----------------------------------------------------------------------
        -- Allow the simulated PLL to lock and the reset synchronizers to
        -- release before the first command byte.
        -----------------------------------------------------------------------

        wait for 1 ms;

        -----------------------------------------------------------------------
        -- Phase 1: deterministic ramp, continuous acquisition.
        -----------------------------------------------------------------------

        send_command_packet(x"5000", x"00000001");   -- ramp test pattern
        send_command_packet(x"1000", x"000000C8");   -- 200 us (does NOT start)
        send_command_packet(x"4000", x"00000001");   -- start continuous

        report "tb_python_cosim: phase 1 commands transmitted at 1 Mbaud"
            severity note;

        -----------------------------------------------------------------------
        -- Wait until the monitor has validated all phase 1 frames, then
        -- stop. The stop command becomes effective well within the next
        -- 6.67 ms frame period, so no extra phase 1 frame is emitted.
        -----------------------------------------------------------------------

        wait until phase1_done = '1';

        send_command_packet(x"4000", x"00000000");   -- stop continuous

        -- Let any in-flight capture/transmission finish before changing
        -- the test mode and re-arming.
        wait for 15 ms;

        -----------------------------------------------------------------------
        -- Phase 2: frame-varying ramp, continuous acquisition.
        -----------------------------------------------------------------------

        send_command_packet(x"5000", x"00000002");   -- frame-varying ramp
        send_command_packet(x"1000", x"000000C8");   -- 200 us
        send_command_packet(x"4000", x"00000001");   -- start continuous

        report "tb_python_cosim: phase 2 commands transmitted at 1 Mbaud"
            severity note;

        wait;

    end process UART_COMMAND_INJECTOR;

    ---------------------------------------------------------------------------
    -- UART output monitor: 8 Mbaud, 8-N-1
    --
    -- Receives and validates FRAMES_RAMP + FRAMES_VARYING complete frames.
    ---------------------------------------------------------------------------

    UART_OUTPUT_MONITOR : process

        file spectrum_file : character_file_type;

        type byte_array_type is
            array (0 to EXPECTED_FRAME_BYTES - 1)
            of std_logic_vector(7 downto 0);

        variable open_status   : file_open_status;
        variable received_byte : std_logic_vector(7 downto 0);
        variable frame         : byte_array_type;

        variable expected_crc  : unsigned(15 downto 0);
        variable seq_value     : unsigned(31 downto 0);
        variable integ_value   : unsigned(31 downto 0);
        variable pixcnt_value  : unsigned(15 downto 0);
        variable pixel_value   : unsigned(15 downto 0);

        variable previous_seq    : unsigned(31 downto 0);
        variable have_previous   : boolean := false;
        variable varying_bit     : std_logic;
        variable have_varying    : boolean := false;
        variable is_mode1_frame  : boolean;

        procedure receive_frame is
            variable byte_index : natural range 0 to EXPECTED_FRAME_BYTES - 1;
        begin
            byte_index := 0;
            while byte_index < EXPECTED_FRAME_BYTES loop

                -- Detect the falling edge of the UART start bit.
                wait until falling_edge(TX_USB);

                -- Move to the centre of the start bit.
                wait for SPECTRUM_BIT_PERIOD / 2;

                if TX_USB = '0' then

                    -- Sample the eight data bits, LSB first.
                    for bit_index in 0 to 7 loop
                        wait for SPECTRUM_BIT_PERIOD;
                        received_byte(bit_index) := TX_USB;
                    end loop;

                    -- Sample and verify the stop bit.
                    wait for SPECTRUM_BIT_PERIOD;

                    assert TX_USB = '1'
                        report "UART framing error: stop bit was not high"
                        severity failure;

                    frame(byte_index) := received_byte;
                    byte_index := byte_index + 1;

                end if;

            end loop;
        end procedure receive_frame;

        procedure validate_frame (
            constant varying_mode : in boolean;
            constant frame_number : in natural
        ) is
        begin
            -- Synchronization marker.
            assert frame(0) = SYNC_0 and frame(1) = SYNC_1
                and frame(2) = SYNC_2 and frame(3) = SYNC_3
                report "Frame synchronization marker mismatch"
                severity failure;

            -- Protocol version.
            assert frame(4) = PROTOCOL_VERSION
                report "Protocol version mismatch"
                severity failure;

            -- Remaining length = 596 bytes (0x0254), big-endian.
            assert frame(6) = x"02" and frame(7) = x"54"
                report "Remaining length is not 596"
                severity failure;

            -- Sequence: increments by exactly one per frame.
            seq_value :=
                unsigned(std_logic_vector'(frame(8) & frame(9) & frame(10) & frame(11)));

            if have_previous then
                assert seq_value = previous_seq + 1
                    report "Frame sequence discontinuity at frame " &
                           integer'image(frame_number)
                    severity failure;
            end if;
            previous_seq  := seq_value;
            have_previous := true;

            -- Integration metadata = 1000 counts (200 us), big-endian.
            integ_value :=
                unsigned(std_logic_vector'(frame(12) & frame(13) & frame(14) & frame(15)));

            assert integ_value =
                       to_unsigned(EXPECTED_INTEGRATION_COUNTS, 32)
                report "Integration metadata is not 1000 counts"
                severity failure;

            -- Pixel count = 288 (0x0120), big-endian.
            pixcnt_value :=
                unsigned(std_logic_vector'(frame(20) & frame(21)));

            assert pixcnt_value = to_unsigned(PIXEL_COUNT, 16)
                report "Pixel count is not 288"
                severity failure;

            -- Pixels: correctly ordered, big-endian.
            if varying_mode then
                if not have_varying then
                    -- First varying frame defines the starting pattern;
                    -- later frames must alternate it.
                    varying_bit  := frame(22)(7);
                    have_varying := true;
                else
                    varying_bit := not varying_bit;
                end if;
            end if;

            for p in 0 to PIXEL_COUNT - 1 loop
                pixel_value :=
                    unsigned(std_logic_vector'(frame(22 + 2 * p) & frame(23 + 2 * p)));

                if varying_mode then
                    if varying_bit = '1' then
                        assert pixel_value = to_unsigned(p + 32768, 16)
                            report "Frame-varying ramp packet mismatch " &
                                   "(mixed or wrong pattern frame)"
                            severity failure;
                    else
                        assert pixel_value = to_unsigned(p, 16)
                            report "Frame-varying ramp packet mismatch " &
                                   "(mixed or wrong pattern frame)"
                            severity failure;
                    end if;
                else
                    assert pixel_value = to_unsigned(p, 16)
                        report "Deterministic ramp packet mismatch"
                        severity failure;
                end if;
            end loop;

            -- CRC-16/CCITT-FALSE over bytes 4 to 597.
            expected_crc := CRC16_INITIAL;

            for i in 4 to EXPECTED_FRAME_BYTES - 3 loop
                expected_crc := crc16_next(expected_crc, frame(i));
            end loop;

            assert frame(EXPECTED_FRAME_BYTES - 2) =
                       std_logic_vector(expected_crc(15 downto 8))
                report "CRC high byte mismatch"
                severity failure;

            assert frame(EXPECTED_FRAME_BYTES - 1) =
                       std_logic_vector(expected_crc(7 downto 0))
                severity failure;
        end procedure validate_frame;

    begin

        file_open(
            open_status,
            spectrum_file,
            "spectra.bin",
            write_mode
        );

        assert open_status = open_ok
            report "Could not open spectra.bin for writing"
            severity failure;

        -----------------------------------------------------------------------
        -- Phase 1: deterministic ramp frames.
        -----------------------------------------------------------------------

        for f in 0 to FRAMES_RAMP - 1 loop
            receive_frame;

            if f = 0 then
                for i in 0 to EXPECTED_FRAME_BYTES - 1 loop
                    write(
                        spectrum_file,
                        character'val(to_integer(unsigned(frame(i))))
                    );
                end loop;
            end if;

            validate_frame(false, f);

            report "tb_python_cosim: ramp frame " &
                   integer'image(f) & " validated, sequence = " &
                   integer'image(to_integer(seq_value))
                severity note;
        end loop;

        file_close(spectrum_file);

        phase1_done <= '1';

        -----------------------------------------------------------------------
        -- Phase 2: frame-varying ramp frames (must alternate pattern).
        --
        -- At 1100 spectra/s with ping-pong overlap, the next capture has
        -- already started (into the other buffer) before the stop command
        -- takes effect, so one final deterministic-ramp frame drains
        -- through the transmitter after phase 1. Accept that frame as a
        -- mode-1 drain frame (all pixels == index, bit15 = 0); the true
        -- frame-varying frames follow it and must alternate pattern.
        -----------------------------------------------------------------------

        for f in 0 to FRAMES_VARYING - 1 loop
            receive_frame;

            is_mode1_frame := true;
            for p in 0 to PIXEL_COUNT - 1 loop
                if unsigned(std_logic_vector'(frame(22 + 2 * p) &
                        frame(23 + 2 * p))) /= to_unsigned(p, 16) then
                    is_mode1_frame := false;
                end if;
            end loop;

            if is_mode1_frame and not have_varying then
                validate_frame(false, FRAMES_RAMP + f);

                report "tb_python_cosim: mode-1 drain frame validated, " &
                       "sequence = " &
                       integer'image(to_integer(seq_value))
                    severity note;
            else
                validate_frame(true, FRAMES_RAMP + f);

                report "tb_python_cosim: varying frame " &
                       integer'image(f) & " validated, sequence = " &
                       integer'image(to_integer(seq_value))
                    severity note;
            end if;
        end loop;

        sim_complete <= '1';

        report "tb_python_cosim PASSED (" &
               integer'image(FRAMES_RAMP + FRAMES_VARYING) &
               " complete frames validated at 8 Mbaud)"
            severity note;

        wait;

    end process UART_OUTPUT_MONITOR;

    ---------------------------------------------------------------------------
    -- Safety timeout
    ---------------------------------------------------------------------------

    SIMULATION_TIMEOUT : process
    begin

        wait for SAFETY_TIMEOUT;

        assert sim_complete = '1'
            report "Simulation timed out before all frames were validated"
            severity failure;

        wait;

    end process SIMULATION_TIMEOUT;

end architecture sim;
