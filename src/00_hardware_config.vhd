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

    -- FPGA-to-host spectrum link: 6 Mbaud using the 60 MHz fast clock.
    constant SPECTRUM_BAUD      : positive := 6000000;
    constant FAST_CLKS_PER_BIT  : positive :=
        FAST_CLOCK_HZ / SPECTRUM_BAUD;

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

    -- Acquisition scheduler target (900 spectra/s in this ping-pong
    -- version; frame period 11,111 sys-clock cycles at 10 MHz).
    constant TARGET_SPECTRA_PER_SECOND : positive := 900;
    constant TARGET_FRAME_PERIOD_CYCLES : positive :=
        SYSTEM_CLOCK_HZ / TARGET_SPECTRA_PER_SECOND;
end package hardware_config;