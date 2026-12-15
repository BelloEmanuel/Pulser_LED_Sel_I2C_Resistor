library ieee;
use ieee.std_logic_1164.all;

entity pulse_system is
    port (
        clk         : in  std_logic;
        uart_rx     : in  std_logic;
        uart_tx     : out std_logic;

        pulse_out   : out std_logic;
        trigger_out : out std_logic;

        led_sel     : out std_logic_vector(1 downto 0);

        i2c_sda     : inout std_logic;
        i2c_scl     : inout std_logic
    );
end entity pulse_system;


architecture rtl of pulse_system is

    -- USB-UART receiver updates rx_byte and allows for update of selected LED
    signal rx_byte       : std_logic_vector(7 downto 0);
    signal byte_received : std_logic;
    signal pulse_enable  : std_logic := '0';

    -- USB-UART transmitter sends acknowledgement commands to the computer
    type ack_state_type is (ACK_IDLE, ACK_SEND, ACK_WAIT_BUSY, ACK_WAIT_DONE);
    signal ack_state    : ack_state_type := ACK_IDLE;
    signal ack_index    : integer range 0 to 7 := 0;
    signal ack_command  : std_logic_vector(7 downto 0) := (others => '0');
    signal ack_tx_data  : std_logic_vector(7 downto 0);
    signal ack_tx_start : std_logic := '0';
    signal ack_tx_busy  : std_logic;

    -- I2C signal needed to address the resistors and perform operations to storage
    type resistance_rx_state_type is (RES_IDLE, RES_TARGET, RES_OPERATION, RES_VALUE_MSB, RES_VALUE_LSB);
    signal resistance_rx_state : resistance_rx_state_type := RES_IDLE;
    signal resistance_target   : std_logic_vector(7 downto 0) := (others => '0');
    signal resistance_value    : std_logic_vector(8 downto 0) := (others => '0');
    signal resistance_operation : std_logic_vector(2 downto 0) := "000";
    signal i2c_start           : std_logic := '0';
    signal i2c_busy            : std_logic;
    signal i2c_done            : std_logic;
    signal i2c_ack_ok          : std_logic;
    signal i2c_addr            : std_logic_vector(6 downto 0) := (others => '0');
    signal i2c_value           : std_logic_vector(8 downto 0) := (others => '0');
    signal i2c_operation       : std_logic_vector(2 downto 0) := "000";
    signal i2c_read_value      : std_logic_vector(8 downto 0);
    signal read_response_pending : std_logic := '0';
    signal clear_read_response : std_logic := '0';  -- signal to reset the read_response_pending to 0
    signal sda_drive_low       : std_logic;
    signal scl_drive_low       : std_logic;
    signal resistance_pending  : std_logic := '0';


begin
    -- create instance of uart-receiver
    UART_INST : entity work.uart_receiver
        generic map (
            CLK_FREQ  => 100_000_000,
            BAUD_RATE => 115_200
        )
        port map (
            clk           => clk,
            uart_rx       => uart_rx,
            rx_byte       => rx_byte,
            byte_received => byte_received
        );

    -- create instance of uart-transmitter
    UART_TX_INST : entity work.uart_transmitter
        generic map (
            CLK_FREQ  => 100_000_000,
            BAUD_RATE => 115_200
        )
        port map (
            clk      => clk,
            tx_data  => ack_tx_data,
            tx_start => ack_tx_start,
            uart_tx  => uart_tx,
            tx_busy  => ack_tx_busy
        );


    -- create instance of the led-selector
    LED_INST : entity work.led_selector
        port map (
            clk           => clk,
            byte_received => byte_received,
            rx_byte       => rx_byte,
            led_sel       => led_sel
        );

    -- create instance of I2C communication
    I2C_INST : entity work.i2c_mcp4561
        generic map (
            CLK_FREQ => 100_000_000,
            I2C_FREQ => 100_000
        )
        port map (
            clk            => clk,
            start          => i2c_start,
            device_addr    => i2c_addr,
            operation      => i2c_operation,
            wiper_value    => i2c_value,
            busy           => i2c_busy,
            done           => i2c_done,
            acknowledge_ok => i2c_ack_ok,
            read_value     => i2c_read_value,
            sda_in         => i2c_sda,
            sda_drive_low  => sda_drive_low,
            scl_drive_low  => scl_drive_low
        );

    -- I2C uses open-drain signals. The FPGA drives only low
    -- the 4.7 kOhm external pull-ups on the PCB bring both lines high
    i2c_sda <= '0' when sda_drive_low = '1' else 'Z';
    i2c_scl <= '0' when scl_drive_low = '1' else 'Z';


    -- UART commands: 's' starts the pulsing and 't' stops it
    process(clk)
    begin
        if rising_edge(clk) then
            if byte_received = '1' then
                case rx_byte is
                    when x"73" => pulse_enable <= '1'; -- ASCII 's'
                    when x"74" => pulse_enable <= '0'; -- ASCII 't'
                    when others => null;
                end case;
            end if;
        end if;
    end process;


    -- The implemented communication protocoll is:
    -- 1.) x"A0" is sent
    -- 2.) the target location is sent
    -- 3.) the operation is sent
    -- 4.) the MSB is sent
    -- 5.) the LSBs are sent
    -- target is either R_SiPM_Bias ("0101111") or R_Boost (0101110), as configured on the PCB
    -- operations: 1=increment, 2=decrement, 3=read EEPROM, 4=read RAM, 5=save RAM to EEPROM
    process(clk)
    begin
        if rising_edge(clk) then
            i2c_start <= '0';

            -- reset read_response_pending if ACK and resistor value has been received
            if clear_read_response = '1' then
                read_response_pending <= '0';
            end if;

            -- a new operation is only allowed if a byte is present and no output is expected (resistance value)
            -- otherwise we would overlap operations
            if byte_received = '1' and resistance_pending = '0' then
                case resistance_rx_state is
                    when RES_IDLE =>
                        -- check for the configured starting condition
                        if rx_byte = x"A0" then
                            resistance_rx_state <= RES_TARGET;
                        end if;
                    when RES_TARGET =>
                        resistance_target <= rx_byte;
                        resistance_rx_state <= RES_OPERATION;
                    when RES_OPERATION =>
                        resistance_operation <= rx_byte(2 downto 0);
                        resistance_rx_state <= RES_VALUE_MSB;
                    when RES_VALUE_MSB =>
                        resistance_value(8) <= rx_byte(0);
                        resistance_rx_state <= RES_VALUE_LSB;
                    when RES_VALUE_LSB =>
                        resistance_value(7 downto 0) <= rx_byte;
                        resistance_rx_state <= RES_IDLE;
                        if resistance_target(6 downto 0) = "0000001" or resistance_target(6 downto 0) = "0000010" then
                            if resistance_target(6 downto 0) = "0000001" then
                                i2c_addr <= "0101111"; -- R_SiPM_Bias
                            else
                                i2c_addr <= "0101110"; -- R_Boost
                            end if;
                            i2c_value          <= resistance_value(8) & rx_byte;
                            i2c_operation      <= resistance_operation;
                            if resistance_operation = "011" or resistance_operation = "100" then
                                read_response_pending <= '1';
                            else
                                read_response_pending <= '0';
                            end if;
                            i2c_start          <= '1';
                            resistance_pending <= '1';
                        end if;
                end case;
            end if;

            if i2c_done = '1' then
                resistance_pending <= '0';
            end if;
        end if;
    end process;

    -- Send "ACK <command>\n" back to computer after a valid command was accepted
    ack_tx_data <= x"41" when ack_index = 0 else -- A
                   x"43" when ack_index = 1 else -- C
                   x"4B" when ack_index = 2 else -- K
                   x"20" when ack_index = 3 else -- Space
                   ack_command when ack_index = 4 else
                   x"0A" when read_response_pending = '0' else
                   ("0000000" & i2c_read_value(8)) when ack_index = 5 else
                   i2c_read_value(7 downto 0) when ack_index = 6 else
                   x"0A";

    process(clk)
    begin
        if rising_edge(clk) then
            ack_tx_start <= '0';

            clear_read_response <= '0';

            case ack_state is
                when ACK_IDLE =>
                    if i2c_done = '1' then
                        if i2c_ack_ok = '1' then
                            ack_command <= x"52"; -- R: resistor command accepted
                        else
                            ack_command <= x"45"; -- E: no I2C acknowledge
                        end if;

                        ack_index <= 0;
                        ack_state <= ACK_SEND;
                    elsif byte_received = '1' and resistance_rx_state = RES_IDLE and resistance_pending = '0' then
                        case rx_byte is
                            when x"31" | x"32" | x"33" | x"72" | x"73" | x"74" =>
                                ack_command <= rx_byte;
                                ack_index   <= 0;
                                ack_state   <= ACK_SEND;
                            when others => null;
                        end case;
                    end if;

                when ACK_SEND =>
                    ack_tx_start <= '1';
                    ack_state    <= ACK_WAIT_BUSY;

                when ACK_WAIT_BUSY =>
                    if ack_tx_busy = '1' then
                        ack_state <= ACK_WAIT_DONE;
                    end if;

                when ACK_WAIT_DONE =>
                    if ack_tx_busy = '0' then
                        if (read_response_pending = '0' and ack_index = 5) or
                           (read_response_pending = '1' and ack_index = 7) then
                            
                            if read_response_pending = '1' then
                                clear_read_response <= '1';
                            end if;

                            ack_state <= ACK_IDLE;
                        else
                            ack_index <= ack_index + 1;
                            ack_state <= ACK_SEND;
                        end if;
                    end if;
            end case;
        end if;
    end process;

    -- Generate the pulse train when enabled.
    PULSE_INST : entity work.pulse_generator
        port map (
            clk         => clk,
            enable      => pulse_enable,
            pulse_out   => pulse_out,
            trigger_out => trigger_out
        );

end architecture rtl;
