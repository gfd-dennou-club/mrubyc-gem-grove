class VL53L1X
  ADDRESS = 0x29
  SHORT  = :short
  MEDIUM = :medium
  LONG   = :long

  # 0x002D..0x0087. The final byte is changed from 0x40 to 0x00 so
  # distance mode/timing/continuous settings can be applied before ranging.
  DEFAULT_CONFIGURATION = [
    0x00,0x00,0x00,0x01,0x02,0x00,0x02,0x08,0x00,0x08,0x10,0x01,0x01,0x00,0x00,0x00,
    0x00,0xff,0x00,0x0f,0x00,0x00,0x00,0x00,0x00,0x20,0x0b,0x00,0x00,0x02,0x0a,0x21,
    0x00,0x00,0x05,0x00,0x00,0x00,0x00,0xc8,0x00,0x00,0x38,0xff,0x01,0x00,0x08,0x00,
    0x00,0x01,0xdb,0x0f,0x01,0xf1,0x0d,0x01,0x68,0x00,0x80,0x08,0xb8,0x00,0x00,0x00,
    0x00,0x0f,0x89,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x01,0x0f,0x0d,0x0e,0x0e,0x00,
    0x00,0x02,0xc7,0xff,0x9b,0x00,0x00,0x00,0x01,0x01,0x00
  ]

  attr_reader :distance, :range_status, :stream_count,
              :distance_mode, :timing_budget_ms, :continuous_period_ms

  def millis
    0
  end

  # continuous: nil = single-shot, 0 = back-to-back, positive = period in ms
  def initialize(i2c, timeout_ms: 500, continuous: nil,
                 distance_mode: LONG, timing_budget_ms: 50)
    @i2c = i2c
    @address = ADDRESS
    @io_timeout = timeout_ms.to_i
    @did_timeout = false
    @distance = 0
    @range_status = 0
    @stream_count = 0
    @continuous_mode = false
    @continuous_period_ms = nil

    reset
    sleep_ms_compat(1)
    raise "VL53L1X not found" if read_reg_16bit(0x010f) != 0xeacc

    DEFAULT_CONFIGURATION.each_with_index do |value, index|
      write_reg(0x002d + index, value)
    end

    # Keep the direction used by the working Python implementation.
    write_reg_16bit(0x001e, read_reg_16bit(0x0022) * 4)

    @fast_osc_frequency = read_reg_16bit(0x0006)
    @osc_calibrate_val = read_reg_16bit(0x00de) & 0x03ff
    raise "VL53L1X oscillator error" if @fast_osc_frequency == 0

    raise "invalid distance_mode" unless set_distance_mode(distance_mode, false)
    raise "invalid timing_budget_ms" unless set_timing_budget(timing_budget_ms)

    if !continuous.nil?
      raise "invalid continuous period" unless start_continuous(continuous)
    end

    sleep_ms_compat(200)
  end

  # VL53L0X-compatible API: true/false; distance is read via attr_reader.
  def read
    @did_timeout = false

    unless @continuous_mode
      write_reg(0x0086, 0x01)
      write_reg(0x0087, 0x10)
    end

    return false unless wait_for_data_ready

    data = read_multi(0x0089, 17)
    @range_status = data[0] & 0x1f
    @stream_count = data[2]
    value = (data[13] << 8) | data[14]

    write_reg(0x0086, 0x01)
    write_reg(0x0087, 0x80) unless @continuous_mode

    if (@range_status == 9 || @range_status == 8) && value < 65535
      @distance = value
      true
    else
      false
    end
  end

  def set_distance_mode(mode, reapply_timing = true)
    return false if @continuous_mode
    mode = normalize_mode(mode)
    return false if mode.nil?

    if mode == SHORT
      write_reg(0x0060, 0x07); write_reg(0x0063, 0x05)
      write_reg(0x0069, 0x38); write_reg(0x0078, 0x07)
      write_reg(0x0079, 0x05); write_reg(0x007a, 0x06); write_reg(0x007b, 0x06)
    elsif mode == MEDIUM
      write_reg(0x0060, 0x0b); write_reg(0x0063, 0x09)
      write_reg(0x0069, 0x78); write_reg(0x0078, 0x0b)
      write_reg(0x0079, 0x09); write_reg(0x007a, 0x0a); write_reg(0x007b, 0x0a)
    else
      write_reg(0x0060, 0x0f); write_reg(0x0063, 0x0d)
      write_reg(0x0069, 0xb8); write_reg(0x0078, 0x0f)
      write_reg(0x0079, 0x0d); write_reg(0x007a, 0x0e); write_reg(0x007b, 0x0e)
    end

    @distance_mode = mode
    return set_timing_budget(@timing_budget_ms) if reapply_timing && !@timing_budget_ms.nil?
    true
  end

  def set_timing_budget(ms)
    return false if @continuous_mode
    ms = ms.to_i
    return false unless [15, 20, 33, 50, 100, 200, 500].include?(ms)
    return false if @distance_mode != SHORT && ms < 33

    pair = timing_registers(@distance_mode, ms)
    return false if pair.nil?
    write_reg_16bit(0x005e, pair[0])
    write_reg_16bit(0x0061, pair[1])
    @timing_budget_ms = ms
    true
  end

  def start_continuous(period_ms = 0)
    return false if @continuous_mode
    period_ms = period_ms.to_i

    if period_ms == 0
      write_reg(0x0086, 0x01)
      write_reg(0x0087, 0x20)
    else
      return false if period_ms < @timing_budget_ms
      # Same calibration convention as the ULD implementation.
      write_reg_32bit(0x006c, period_ms * @osc_calibrate_val)
      write_reg(0x0086, 0x01)
      write_reg(0x0087, 0x40)
    end

    @continuous_mode = true
    @continuous_period_ms = period_ms
    true
  end

  def stop_continuous
    write_reg(0x0087, 0x80)
    @continuous_mode = false
    @continuous_period_ms = nil
    true
  end

  def timeout_occurred?
    value = @did_timeout
    @did_timeout = false
    value
  end

  def read_reg(reg)
    @i2c.read(@address, 1, (reg >> 8) & 0xff, reg & 0xff).bytes[0]
  end

  def read_reg_16bit(reg)
    data = @i2c.read(@address, 2, (reg >> 8) & 0xff, reg & 0xff).bytes
    (data[0] << 8) | data[1]
  end

  def read_multi(reg, count)
    @i2c.read(@address, count, (reg >> 8) & 0xff, reg & 0xff).bytes
  end

  def write_reg(reg, value)
    @i2c.write(@address, [(reg >> 8) & 0xff, reg & 0xff, value & 0xff])
  end

  def write_reg_16bit(reg, value)
    @i2c.write(@address, [(reg >> 8) & 0xff, reg & 0xff,
                          (value >> 8) & 0xff, value & 0xff])
  end

  def write_reg_32bit(reg, value)
    @i2c.write(@address, [(reg >> 8) & 0xff, reg & 0xff,
                          (value >> 24) & 0xff, (value >> 16) & 0xff,
                          (value >> 8) & 0xff, value & 0xff])
  end

  private

  def normalize_mode(mode)
    return SHORT if mode == SHORT || mode == "short" || mode == 1
    return MEDIUM if mode == MEDIUM || mode == "medium" || mode == 2
    return LONG if mode == LONG || mode == "long" || mode == 3
    nil
  end

  def timing_registers(mode, ms)
    if mode == SHORT
      table = {
        15 => [0x001d,0x0027], 20 => [0x0051,0x006e],
        33 => [0x00d6,0x006e], 50 => [0x01ae,0x01e8],
        100 => [0x02e1,0x0388], 200 => [0x03e1,0x0496],
        500 => [0x0591,0x05c1]
      }
    else
      table = {
        33 => [0x001d,0x0027], 50 => [0x0051,0x006e],
        100 => [0x00d6,0x006e], 200 => [0x01ae,0x01e8],
        500 => [0x02e1,0x0388]
      }
    end
    table[ms]
  end

  def data_ready?
    polarity = ((read_reg(0x0030) & 0x10) == 0) ? 1 : 0
    (read_reg(0x0031) & 0x01) == polarity
  end

  def wait_for_data_ready
    start_time = millis
    until data_ready?
      now = millis
      if @io_timeout > 0 && now != 0 && (now - start_time) > @io_timeout
        @did_timeout = true
        return false
      end
    end
    true
  end

  def reset
    write_reg(0x0000, 0x00)
    sleep_ms_compat(100)
    write_reg(0x0000, 0x01)
  end

  def sleep_ms_compat(ms)
    sleep_ms(ms)
  end
end
=begin
# Example
 i2c = I2C.new
 tof = VL53L1X.new(i2c)
# tof = VL53L1X.new(
#   i2c,
#   continuous: 100,
#   distance_mode: :short,
#   timing_budget_ms: 50
# )

 loop do
   if tof.read
     puts "Distance: #{tof.distance} mm"
   else
     puts "Measurement failed: #{tof.range_status}"
   end
   sleep 0.1
 end
=end
