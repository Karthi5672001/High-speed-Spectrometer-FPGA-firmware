-------------------------------------------------------------------------------
-- FILE: 00_hardware_config.vhd
--
-- PURPOSE:
--   Defines the hardware-dependent timing and size constants used throughout
--   the Artix-7 spectrometer firmware.
--
-- ROLE IN THE SPECTROMETER FIRMWARE:
--   This package provides one central location for parameters that describe:
--
--     - FPGA internal clock frequencies
--     - Detector clock frequency
--     - UART baud rates
--     - UART clock-divider values
--     - Number of spectrum pixels
--     - Integration-time limits and defaults
--     - Detector and ADC timing delays
--     - Target spectrum repetition rate
--
--   Other VHDL modules import these constants using:
--
--       use work.hardware_config.all;
--
--   Centralizing the settings prevents timing values from being duplicated
--   across several modules and ensures that the command controller, detector
--   interface, UARTs, frame transmitter, and scheduler use consistent values.
--
-- IMPORTANT:
--   If a clock frequency or UART baud rate is changed, regenerate the Vivado
--   Clocking Wizard and rerun all simulations, synthesis, implementation,
--   timing analysis, and hardware tests.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;

package hardware_config is
    constant SYSTEM_CLOCK_HZ : positive := 10000000;
    constant FAST_CLOCK_HZ   : positive := 60000000;
    constant DEVICE_CLOCK_HZ : positive := 5000000;

    -- Host-to-FPGA command link: 1 Mbaud using the 60 MHz fast clock.
    constant COMMAND_BAUD         : positive := 1000000;
    constant COMMAND_CLKS_PER_BIT : positive :=
        FAST_CLOCK_HZ / COMMAND_BAUD;

    -- FPGA-to-host spectrum link: 8 Mbaud (fractional divider, see below) using the 60 MHz fast clock.
    constant SPECTRUM_BAUD      : positive := 8000000;
    constant FAST_CLKS_PER_BIT  : positive :=
        FAST_CLOCK_HZ / SPECTRUM_BAUD;

    -- Fractional part of the spectrum bit period. 60 MHz / 8 Mbaud is
    -- 7.5 clocks/bit, not an integer: FAST_CLKS_PER_BIT (= 7) is the
    -- minimum clocks per bit and the transmitter alternates 7- and
    -- 8-clock bits (Bresenham) for an average of exactly 7.5.
    -- (8 Mbaud is used instead of 7.5 Mbaud because the FT2232H bridge
    -- divisor cannot realise 7.5 Mbaud within tolerance; see top level.)
    constant SPECTRUM_BIT_FRAC_NUM : natural := 1;
    constant SPECTRUM_BIT_FRAC_DEN : positive := 2;

    constant PIXEL_COUNT : positive := 288;

    constant DEFAULT_INTEGRATION_US : natural := 200;
    constant MIN_INTEGRATION_US     : natural := 10;
    constant MAX_INTEGRATION_US     : natural := 20000000;
    constant COUNTS_PER_US          : positive :=
        DEVICE_CLOCK_HZ / 1000000;

    constant FIRST_PIXEL_DELAY : natural := 92;

    -- Reserved detector parameters; currently unused by detector_capture.
    constant START_HIGH_COMPENSATION : natural := 48;
    constant START_LOW_COUNTS        : natural := 1000;

    -- Acquisition scheduler target (1100 spectra/s in this version).
    constant TARGET_SPECTRA_PER_SECOND : positive := 1100;
    constant TARGET_FRAME_PERIOD_CYCLES : positive :=
        SYSTEM_CLOCK_HZ / TARGET_SPECTRA_PER_SECOND;
end package hardware_config;