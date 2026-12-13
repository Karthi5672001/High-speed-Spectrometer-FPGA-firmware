-------------------------------------------------------------------------------
-- FILE: tb_command_controller.vhd
--
-- PURPOSE:
--   Verify command_controller.vhd command semantics.
--
-- REVISION NOTE (asymmetric 1 Mbaud command / 6 Mbaud spectrum version):
--   Command 0x1000 configures the integration time and must NOT start
--   acquisition. Continuous acquisition is started only by 0x4000 with
--   data bit 0 = '1'. The previous version of this testbench asserted that
--   0x1000 raised run_enable; that expectation is stale and has been
--   corrected here. The RTL (0x1000 -> run_enable <= '0') is the required
--   behaviour and is unchanged.
--
-- CLOCK:
--   10 MHz system clock (100 ns period), matching the sys_clk domain in
--   spectrometer_top.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;
use work.hardware_config.all;
use work.protocol_types.all;

entity tb_command_controller is
end tb_command_controller;

architecture sim of tb_command_controller is
    constant CLK_PERIOD : time := 100 ns;
    signal clk : std_logic := '0';
    signal reset : std_logic := '1';
    signal command_in : command_type := COMMAND_IDLE;
    signal run_enable, single_request, command_pulse : std_logic;
    signal integration_counts, accepted_count : unsigned(31 downto 0);
    signal test_mode : std_logic_vector(1 downto 0);
begin
    clk <= not clk after CLK_PERIOD / 2;

    DUT : entity work.command_controller
        port map (
            clock => clk, reset => reset, command_in => command_in,
            run_enable => run_enable, single_request => single_request,
            integration_counts => integration_counts, test_mode => test_mode,
            accepted_count => accepted_count, command_pulse => command_pulse
        );

    STIMULUS : process
        -- Drive one complete command for one clock and check that the
        -- one-cycle command_pulse is generated.
        procedure issue_command(
            constant command_id_value : in std_logic_vector(15 downto 0);
            constant data_value : in std_logic_vector(31 downto 0)) is
        begin
            wait until falling_edge(clk);
            command_in.command_id <= command_id_value;
            command_in.data <= data_value;
            command_in.valid <= '1';
            wait until rising_edge(clk);
            wait for 1 ns;
            assert command_pulse = '1' report "accepted command did not generate command_pulse" severity failure;
            wait until falling_edge(clk);
            command_in.valid <= '0';
        end procedure;
    begin
        wait for 250 ns;
        wait until falling_edge(clk);
        reset <= '0';
        wait until rising_edge(clk);
        wait for 1 ns;

        assert run_enable = '0' report "acquisition enabled after reset" severity failure;
        assert integration_counts = to_unsigned(1000, 32) report "200 us default is not 1000 counts" severity failure;
        assert accepted_count = to_unsigned(0, 32) report "accepted count not reset" severity failure;

        -----------------------------------------------------------------------
        -- 0x1000: configure integration time only.
        -- It must update integration_counts but must NOT start acquisition.
        -----------------------------------------------------------------------
        issue_command(x"1000", x"000000C8");
        assert run_enable = '0' report "0x1000 must configure integration without starting acquisition" severity failure;
        assert integration_counts = to_unsigned(1000, 32) report "200 us command did not produce 1000 counts" severity failure;
        assert accepted_count = to_unsigned(1, 32) report "accepted count mismatch after integration command" severity failure;

        -----------------------------------------------------------------------
        -- 0x4000 data=0: stop (already stopped, run_enable stays low).
        -----------------------------------------------------------------------
        issue_command(x"4000", x"00000000");
        assert run_enable = '0' report "stop command did not stop acquisition" severity failure;
        assert accepted_count = to_unsigned(2, 32) report "accepted count mismatch after stop" severity failure;

        -----------------------------------------------------------------------
        -- 0x4000 data=1: explicitly start continuous acquisition.
        -----------------------------------------------------------------------
        issue_command(x"4000", x"00000001");
        assert run_enable = '1' report "start command did not enable continuous acquisition" severity failure;
        assert accepted_count = to_unsigned(3, 32) report "accepted count mismatch after start" severity failure;

        -----------------------------------------------------------------------
        -- 0x4001: single-frame request, one-clock pulse on single_request.
        -----------------------------------------------------------------------
        issue_command(x"4001", x"00000000");
        assert single_request = '1' report "single-frame request pulse missing" severity failure;
        wait until rising_edge(clk); wait for 1 ns;
        assert single_request = '0' report "single-frame request was not one clock" severity failure;
        assert accepted_count = to_unsigned(4, 32) report "accepted count mismatch after single request" severity failure;

        -----------------------------------------------------------------------
        -- 0x5000: select test-pattern mode.
        -----------------------------------------------------------------------
        issue_command(x"5000", x"00000002");
        assert test_mode = "10" report "test mode selection mismatch" severity failure;
        assert accepted_count = to_unsigned(5, 32) report "accepted count mismatch after test-mode command" severity failure;

        -----------------------------------------------------------------------
        -- Integration-time sweep (0x1000): every requested value must be
        -- accepted at the exact 5 MHz detector-clock resolution
        -- (COUNTS_PER_US = 5), with no rounding beyond that resolution,
        -- and must NOT start acquisition.
        -----------------------------------------------------------------------
        issue_command(x"1000", x"00000019");  -- 25 us
        assert integration_counts = to_unsigned(125, 32) report "25 us sweep: expected 125 counts" severity failure;
        assert run_enable = '0' report "25 us sweep: 0x1000 must not start acquisition" severity failure;
        assert accepted_count = to_unsigned(6, 32) report "accepted count mismatch after 25 us sweep command" severity failure;

        issue_command(x"1000", x"00000032");  -- 50 us
        assert integration_counts = to_unsigned(250, 32) report "50 us sweep: expected 250 counts" severity failure;
        assert accepted_count = to_unsigned(7, 32) report "accepted count mismatch after 50 us sweep command" severity failure;

        issue_command(x"1000", x"00000048");  -- 72 us
        assert integration_counts = to_unsigned(360, 32) report "72 us sweep: expected 360 counts" severity failure;
        assert accepted_count = to_unsigned(8, 32) report "accepted count mismatch after 72 us sweep command" severity failure;

        issue_command(x"1000", x"0000007D");  -- 125 us
        assert integration_counts = to_unsigned(625, 32) report "125 us sweep: expected 625 counts" severity failure;
        assert accepted_count = to_unsigned(9, 32) report "accepted count mismatch after 125 us sweep command" severity failure;

        issue_command(x"1000", x"000000AA");  -- 170 us
        assert integration_counts = to_unsigned(850, 32) report "170 us sweep: expected 850 counts" severity failure;
        assert accepted_count = to_unsigned(10, 32) report "accepted count mismatch after 170 us sweep command" severity failure;

        issue_command(x"1000", x"000000FA");  -- 250 us
        assert integration_counts = to_unsigned(1250, 32) report "250 us sweep: expected 1250 counts" severity failure;
        assert accepted_count = to_unsigned(11, 32) report "accepted count mismatch after 250 us sweep command" severity failure;

        issue_command(x"1000", x"00000177");  -- 375 us
        assert integration_counts = to_unsigned(1875, 32) report "375 us sweep: expected 1875 counts" severity failure;
        assert accepted_count = to_unsigned(12, 32) report "accepted count mismatch after 375 us sweep command" severity failure;

        issue_command(x"1000", x"000001F4");  -- 500 us
        assert integration_counts = to_unsigned(2500, 32) report "500 us sweep: expected 2500 counts" severity failure;
        assert run_enable = '0' report "500 us sweep: 0x1000 must not start acquisition" severity failure;
        assert accepted_count = to_unsigned(13, 32) report "accepted count mismatch after 500 us sweep command" severity failure;

        -----------------------------------------------------------------------
        -- Unsupported command: ignored, no pulse, no count increment.
        -----------------------------------------------------------------------
        wait until falling_edge(clk);
        command_in.command_id <= x"9999";
        command_in.data <= (others => '0');
        command_in.valid <= '1';
        wait until rising_edge(clk); wait for 1 ns;
        assert command_pulse = '0' report "unsupported command was accepted" severity failure;
        assert accepted_count = to_unsigned(13, 32) report "unsupported command changed count" severity failure;
        wait until falling_edge(clk); command_in.valid <= '0';

        report "tb_command_controller PASSED" severity note;
        wait;
    end process;
end sim;
