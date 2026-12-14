library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- I2C communication with the two resistors on the PCB
-- SDA/SCL are open drain, so they have to be actively driven low, otherwise released.
-- Pull-Up resistors in the PCB provide a standard High signal
entity i2c_mcp4561 is
    generic (CLK_FREQ : positive := 100_000_000; I2C_FREQ : positive := 100_000);

    port (
        clk : in std_logic;
        start : in std_logic;
        device_addr : in std_logic_vector(6 downto 0);
        operation : in std_logic_vector(2 downto 0);
        wiper_value : in std_logic_vector(8 downto 0);
        busy : out std_logic;
        done : out std_logic;
        acknowledge_ok : out std_logic;
        read_value : out std_logic_vector(8 downto 0);
        sda_in : in std_logic;
        sda_drive_low : out std_logic;
        scl_drive_low : out std_logic
        );
end entity;

architecture rtl of i2c_mcp4561 is
    -- Operations to perform
    constant OP_SET : std_logic_vector(2 downto 0) := "000";
    constant OP_INC : std_logic_vector(2 downto 0) := "001";
    constant OP_DEC : std_logic_vector(2 downto 0) := "010";
    constant OP_READ_EE : std_logic_vector(2 downto 0) := "011";
    constant OP_READ_RAM : std_logic_vector(2 downto 0) := "100";
    constant OP_SAVE : std_logic_vector(2 downto 0) := "101";

    constant HALF_CLKS : positive := CLK_FREQ / (I2C_FREQ * 2);
    constant EEPROM_WAIT_TICKS : positive := I2C_FREQ / 50; -- 10 ms maximum

    type phase_type is (WRITE_INITIAL, READ_STREAM, WRITE_EEPROM);
    type state_type is (IDLE, START_A, START_B, TX_LOW, TX_HIGH, ACK_LOW, ACK_HIGH, RX_LOW, RX_HIGH, MASTER_ACK_LOW, MASTER_ACK_HIGH, STOP_A, STOP_B, STOP_C, EEPROM_WAIT, FINISHED);

    signal state : state_type := IDLE;
    signal phase : phase_type := WRITE_INITIAL;
    signal divider : integer range 0 to HALF_CLKS - 1 := 0;
    signal tick : std_logic := '0';
    signal byte_index : integer range 0 to 2 := 0;
    signal bit_index : integer range 0 to 7 := 7;
    signal rx_byte_index : integer range 0 to 1 := 0;
    signal rx_data : std_logic_vector(7 downto 0) := (others => '0');
    signal addr_r : std_logic_vector(6 downto 0) := (others => '0');
    signal op_r : std_logic_vector(2 downto 0) := OP_SET;
    signal value_r : std_logic_vector(8 downto 0) := (others => '0');
    signal read_r : std_logic_vector(8 downto 0) := (others => '0');
    signal ack_r : std_logic := '1';
    signal done_r : std_logic := '0';
    signal wait_count : integer range 0 to EEPROM_WAIT_TICKS := 0;
    
    function tx_count(ph : phase_type; op : std_logic_vector(2 downto 0)) return integer is
    begin
        if ph = WRITE_EEPROM then
            return 3;
        elsif ph = READ_STREAM then
            return 1;
        elsif op = OP_INC or op = OP_DEC or op = OP_READ_EE or op = OP_READ_RAM or op = OP_SAVE then
            return 2;
        else
            return 3;
        end if;
    end function;

    function tx_byte(idx : integer; ph : phase_type; a : std_logic_vector(6 downto 0); op : std_logic_vector(2 downto 0); val : std_logic_vector(8 downto 0)) return std_logic_vector is
    begin
        -- control byte
        if ph = READ_STREAM then return a & '1';  -- Read-Byte to send: '010111'b + A0 + '1'b
        elsif idx = 0 then return a & '0';  -- write-Byte to send: '010111'b + A0 + '0'b

        -- command byte
        -- syntax: AD3+AD2+AD1+AD0 + Command (2bit) + 0 (this value is irelevant) + D8
        elsif idx = 1 then

            -- writing to non-volatile memory: address "02h"
            -- writing has command bits: "00"
            -- value of D8 is relevant
            if ph = WRITE_EEPROM then
                return "0010000" & val(8);
            end if;

            -- increment only works on the volatile wiper: address "00h"
            -- increment has command bits: "01"
            -- value of D8 is irelevant -> set to 0
            if op = OP_INC then
                return "00000100";

            -- decrement only works on the volatile wiper: address "00h"
            -- decrement has command bits: "10"
            -- value of D8 is irelevant -> set to 0
            elsif op = OP_DEC then
                return "00001000";

            -- reading from volatile memory: address "00h"
            -- saving first reads the volatile memory: address "00h"
            -- reading has command bits: "11"
            -- value of D8 is irelevant
            elsif op = OP_READ_RAM or op = OP_SAVE then
                return "00001100";

            -- reading from non-volatile memory: address "02h"
            -- reading has command bits: "11"
            -- value of D8 is irelevant
            elsif op = OP_READ_EE then
                return "00101100";
            else return "0000000" & val(8);
            end if;
        else
            return val(7 downto 0);
        end if;
    end function;

begin
    process(clk)
    begin 
        if rising_edge(clk) then
            tick <= '0';

            if state = IDLE then
                divider <= 0;
            elsif divider = HALF_CLKS - 1 then
                divider <= 0;
                tick <= '1';
            else
                divider <= divider + 1;
            end if;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            done_r <= '0';
            if state = IDLE then
                if start = '1' then
                    addr_r <= device_addr;
                    op_r <= operation;
                    value_r <= wiper_value;
                    phase <= WRITE_INITIAL;
                    byte_index <= 0;
                    bit_index <= 7;
                    ack_r <= '1';
                    state <= START_A;
                end if;
            elsif tick = '1' then 
                case state is
                    when START_A =>
                        state <= START_B;
                    when START_B =>
                        state <= TX_LOW;
                    when TX_LOW =>
                        state <= TX_HIGH;
                    when TX_HIGH =>
                        if bit_index = 0 then
                            state <= ACK_LOW;
                        else
                            bit_index <= bit_index - 1;
                            state <= TX_LOW;
                        end if;
                    when ACK_LOW =>
                        state <= ACK_HIGH;
                    when ACK_HIGH =>
                        if sda_in /= '0' then
                            ack_r <= '0';
                        end if;
                        if byte_index = tx_count(phase, op_r) - 1 then
                            if phase = READ_STREAM then
                                rx_byte_index <= 0;
                                bit_index <= 7;
                                state <= RX_LOW;
                            else
                                state <= STOP_A;
                            end if;
                        else
                            byte_index <= byte_index + 1;
                            bit_index <= 7;
                            state <= TX_LOW;
                        end if;
                    when RX_LOW =>
                        state <= RX_HIGH;
                    when RX_HIGH =>
                        if sda_in = '0' then
                            rx_data(bit_index) <= '0';
                        else
                            rx_data(bit_index) <= '1';
                        end if;
                        if bit_index = 0 then
                            state <= MASTER_ACK_LOW;
                        else
                            bit_index <= bit_index - 1;
                            state <= RX_LOW;
                        end if;
                    when MASTER_ACK_LOW =>
                        state <= MASTER_ACK_HIGH;
                    when MASTER_ACK_HIGH =>
                        if rx_byte_index = 0 then
                            read_r(8) <= rx_data(0);
                            rx_byte_index <= 1;
                            bit_index <= 7;
                            state <= RX_LOW;
                        else
                            read_r(7 downto 0) <= rx_data;
                            state <= STOP_A;
                        end if;
                    when STOP_A =>
                        state <= STOP_B;
                    when STOP_B =>
                    state <= STOP_C;
                    when STOP_C =>
                        if phase = WRITE_INITIAL and (op_r = OP_READ_EE or op_r = OP_READ_RAM or op_r = OP_SAVE) then
                            phase <= READ_STREAM;
                            byte_index <= 0;
                            bit_index <= 7;
                            state <= START_A;
                        elsif phase = READ_STREAM and op_r = OP_SAVE then
                            phase <= WRITE_EEPROM;
                            value_r <= read_r;
                            byte_index <= 0;
                            bit_index <= 7;
                            state <= START_A;
                        elsif phase = WRITE_EEPROM then
                            wait_count <= 0;
                            state <= EEPROM_WAIT;
                        else 
                            state <= FINISHED;
                        end if;
                    when EEPROM_WAIT =>
                        if wait_count = EEPROM_WAIT_TICKS - 1 then
                            state <= FINISHED;
                        else
                            wait_count <= wait_count + 1;
                        end if;
                    when FINISHED =>
                        done_r <= '1';
                        state <= IDLE;
                    when others =>
                        state <= IDLE;
                    end case;
                end if;
            end if;
    end process;
    
    process(state, phase, byte_index, bit_index, addr_r, op_r, value_r, rx_byte_index)
        variable current : std_logic_vector(7 downto 0);

    begin
        current := tx_byte(byte_index, phase, addr_r, op_r, value_r);
        sda_drive_low <= '0';
        scl_drive_low <= '0';
        case state is
            when START_B | TX_LOW | ACK_LOW | RX_LOW | MASTER_ACK_LOW | STOP_A =>
            scl_drive_low <= '1';
            when others => null;
        end case;

        case state is
            when START_A | START_B | STOP_A | STOP_B =>
                sda_drive_low <= '1';
            when TX_LOW | TX_HIGH =>
                if current(bit_index) = '0' then
                    sda_drive_low <= '1';
                end if;
            when MASTER_ACK_LOW | MASTER_ACK_HIGH =>
                if rx_byte_index = 0 then
                    sda_drive_low <= '1';
                end if;
            when others => null;
        end case;
    end process;
    busy <= '0' when state = IDLE else '1';
    done <= done_r;
    acknowledge_ok <= ack_r;
    read_value <= read_r;
end architecture;
