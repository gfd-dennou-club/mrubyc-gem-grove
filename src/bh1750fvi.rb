class BH1750FVI
  # I2Cアドレス
  DEFAULT_ADDRESS = 0x23
  ALT_ADDRESS     = 0x5C

  # 電源・リセットコマンド
  POWER_DOWN = 0x00
  POWER_ON   = 0x01
  RESET      = 0x07

  # 連続測定モード
  CONTINUOUS_HIGH_RES   = 0x10
  CONTINUOUS_HIGH_RES_2 = 0x11
  CONTINUOUS_LOW_RES    = 0x13

  # 1回測定モード
  ONE_TIME_HIGH_RES   = 0x20
  ONE_TIME_HIGH_RES_2 = 0x21
  ONE_TIME_LOW_RES    = 0x23

  MODES = {
    continuous_high:   CONTINUOUS_HIGH_RES,
    continuous_high2:  CONTINUOUS_HIGH_RES_2,
    continuous_low:    CONTINUOUS_LOW_RES,
    one_time_high:     ONE_TIME_HIGH_RES,
    one_time_high2:    ONE_TIME_HIGH_RES_2,
    one_time_low:      ONE_TIME_LOW_RES
  }

  # 工場出荷時のMeasurement Time設定
  DEFAULT_MTREG = 69

  def initialize(i2c, options = {})
    @i2c = i2c

    @addr  = options[:address] || DEFAULT_ADDRESS
    @mode  = options[:mode] || :continuous_high
    @mtreg = options[:mtreg] || DEFAULT_MTREG

    @lux = 0.0
    @initialized = false

    # モードの確認
    if MODES[@mode].nil?
      puts "BH1750: invalid mode"
      return
    end

    # MTregの範囲
    @mtreg = @mtreg.to_i

    if @mtreg < 31
      @mtreg = 31
    elsif @mtreg > 254
      @mtreg = 254
    end

    # センサーを起動
    unless write_command(POWER_ON)
      puts "BH1750: sensor not found"
      return
    end

    sleep_ms(1)

    # 前回値をクリア
    unless write_command(RESET)
      puts "BH1750: reset failed"
      return
    end

    # Measurement Timeを設定
    unless set_mtreg(@mtreg)
      puts "BH1750: MTreg setup failed"
      return
    end

    # 測定開始
    unless write_command(MODES[@mode])
      puts "BH1750: mode setup failed"
      return
    end

    # 最初の測定完了を待つ
    sleep_ms(measurement_wait_ms)

    @initialized = true

  rescue => e
    puts "BH1750 initialize error:"
    puts e.message
    @initialized = false
  end

  # 照度を読み込む
  #
  # 成功時: true
  # 失敗時: false
  def read
    return false unless @initialized

    # One Timeモードでは、測定のたびに
    # 測定コマンドを再送する必要がある
    if one_time_mode?
      unless write_command(POWER_ON)
        return false
      end

      unless write_command(MODES[@mode])
        return false
      end

      sleep_ms(measurement_wait_ms)
    end

    # BH1750はレジスタアドレスを指定せず、
    # 測定結果を直接2バイト読み出す
    res = @i2c.read(@addr, 2)

    return false if res.nil?
    return false if res.length < 2

    d = res.bytes

    raw =
      (d[0] << 8) |
      d[1]

    # データシートの換算
    #
    # High Resolution:
    #   lux = raw / 1.2
    #
    # MTregを変更した場合:
    #   lux = raw / 1.2 * 69 / MTreg
    lux =
      raw.to_f /
      1.2 *
      DEFAULT_MTREG.to_f /
      @mtreg.to_f

    # High Resolution Mode 2は感度が2倍なので、
    # さらに2で割る
    if high_resolution_2_mode?
      lux /= 2.0
    end

    @lux = lux

    true

  rescue => e
    puts "BH1750 read error:"
    puts e.message
    false
  end

  # 照度をluxで返す
  def lux
    @lux
  end

  # lightでも同じ値を返せるようにする
  def light
    @lux
  end

  # 使用中のI2Cアドレス
  def address
    @addr
  end

  # 使用中の測定モード
  def mode
    @mode
  end

  # 使用中のMeasurement Time値
  def mtreg
    @mtreg
  end

  # センサーをPower Down状態にする
  def power_down
    result = write_command(POWER_DOWN)

    if result
      @initialized = false
    end

    result
  end

  # センサーを再起動する
  def power_on
    unless write_command(POWER_ON)
      return false
    end

    sleep_ms(1)

    unless set_mtreg(@mtreg)
      return false
    end

    unless write_command(MODES[@mode])
      return false
    end

    sleep_ms(measurement_wait_ms)

    @initialized = true
    true

  rescue => e
    puts "BH1750 power_on error:"
    puts e.message
    false
  end

  private

  def write_command(command)
    @i2c.write(@addr, [command])
    true

  rescue
    false
  end

  def set_mtreg(value)
    # MTreg上位3ビット
    high_command =
      0x40 |
      ((value >> 5) & 0x07)

    # MTreg下位5ビット
    low_command =
      0x60 |
      (value & 0x1F)

    return false unless write_command(high_command)
    return false unless write_command(low_command)

    true
  end

  def one_time_mode?
    @mode == :one_time_high ||
      @mode == :one_time_high2 ||
      @mode == :one_time_low
  end

  def high_resolution_2_mode?
    @mode == :continuous_high2 ||
      @mode == :one_time_high2
  end

  def low_resolution_mode?
    @mode == :continuous_low ||
      @mode == :one_time_low
  end

  def measurement_wait_ms
    # 測定時間はMTregに比例する
    #
    # High Resolution:
    #   標準約120 ms
    #
    # Low Resolution:
    #   標準約16 ms
    #
    # 少し余裕を持たせて待つ
    if low_resolution_mode?
      wait =
        24.0 *
        @mtreg.to_f /
        DEFAULT_MTREG.to_f
    else
      wait =
        180.0 *
        @mtreg.to_f /
        DEFAULT_MTREG.to_f
    end

    wait.to_i + 1
  end
end

=begin
i2c = I2C.new

light = BH1750FVI.new(
  i2c,
  mode: :continuous_high
)

loop do
  if light.read
    puts "lux: #{light.lux}"
  else
    puts "read failed"
  end

  sleep 1
end
=end
