class QMP6988
  # I2Cアドレス
  ADDRESSES = [0x70, 0x56]

  # レジスタ
  REG_CALIBRATION = 0xA0
  REG_CHIP_ID     = 0xD1
  REG_RESET       = 0xE0
  REG_CONFIG      = 0xF1
  REG_STATUS      = 0xF3
  REG_CTRL_MEAS   = 0xF4
  REG_PRESSURE    = 0xF7

  CHIP_ID = 0x5C

  # オーバーサンプリング設定
  OVERSAMPLING = {
    skipped: 0,
    x1:  1,
    x2:  2,
    x4:  3,
    x8:  4,
    x16: 5,
    x32: 6,
    x64: 7
  }

  # 動作モード
  MODE_SLEEP  = 0x00
  MODE_FORCED = 0x01
  MODE_NORMAL = 0x03

  def initialize(i2c, options = {})
    @i2c = i2c
    @addr = nil

    @temperature = 0.0
    @pressure = 0.0

    # 既定値
    osr_t = options[:osr_t] || :x1
    osr_p = options[:osr_p] || :x8
    filter = options[:filter] || 2

    # アドレスが明示された場合は、そのアドレスだけを調べる
    address = options[:address]

    if address
      addresses = [address]
    else
      addresses = ADDRESSES
    end

    # センサーを検索
    addresses.each do |addr|
      begin
        res = @i2c.read(addr, 1, REG_CHIP_ID)

        if res && res.length >= 1
          if res.bytes[0] == CHIP_ID
            @addr = addr
            break
          end
        end
      rescue
      end
    end

    if @addr.nil?
      puts "QMP6988: Sensor not found"
      return
    end

    # ソフトウェアリセット
    begin
      @i2c.write(@addr, [REG_RESET, 0xE6])
      sleep 0.05
    rescue => e
      puts "QMP6988 reset error:"
      puts e.message
      @addr = nil
      return
    end

    # リセット後にもう一度チップIDを確認
    begin
      res = @i2c.read(@addr, 1, REG_CHIP_ID)

      if res.nil? || res.length < 1
        puts "QMP6988: Chip ID read failed"
        @addr = nil
        return
      end

      if res.bytes[0] != CHIP_ID
        puts "QMP6988: Invalid chip ID"
        puts res.bytes[0]
        @addr = nil
        return
      end
    rescue => e
      puts "QMP6988 chip ID error:"
      puts e.message
      @addr = nil
      return
    end

    # NVM補正係数を読み出す
    unless read_calibration
      puts "QMP6988: Calibration read failed"
      @addr = nil
      return
    end

    # フィルタ設定
    #
    # config[2:0]
    # 0: OFF
    # 1: 2
    # 2: 4
    # 3: 8
    # 4: 16
    # 5: 32
    filter_value = filter.to_i
    filter_value = 0 if filter_value < 0
    filter_value = 5 if filter_value > 5

    @i2c.write(@addr, [REG_CONFIG, filter_value])

    ot = OVERSAMPLING[osr_t]
    op = OVERSAMPLING[osr_p]

    ot = OVERSAMPLING[:x1] if ot.nil?
    op = OVERSAMPLING[:x8] if op.nil?

    # 温度オーバーサンプリング
    # 圧力オーバーサンプリング
    # Normal mode
    ctrl =
      (ot << 5) |
      (op << 2) |
      MODE_NORMAL

    @i2c.write(@addr, [REG_CTRL_MEAS, ctrl])

    # 最初の測定完了を待つ
    sleep 0.1

  rescue => e
    puts "QMP6988 initialize error:"
    puts e.message
    @addr = nil
  end

  def read
    return false if @addr.nil?

    # REG_PRESSURE 0xF7から6バイト
    #
    # 0xF7～0xF9: 圧力
    # 0xFA～0xFC: 温度
    res = @i2c.read(@addr, 6, REG_PRESSURE)

    return false if res.nil?
    return false if res.length < 6

    d = res.bytes

    # 初期化直後など、測定値がまだ更新されていない場合
    if d[0] == 0 &&
       d[1] == 0 &&
       d[2] == 0 &&
       d[3] == 0 &&
       d[4] == 0 &&
       d[5] == 0
      return false
    end

    # 24ビット値を構成
    press_txd =
      (d[0] << 16) |
      (d[1] << 8)  |
      d[2]

    temp_txd =
      (d[3] << 16) |
      (d[4] << 8)  |
      d[5]

    # データシート記載のオフセットを引く
    dp = press_txd - 8_388_608
    dt = temp_txd  - 8_388_608

    # ここからはすべてFloatで補正する
    dt_f = dt.to_f
    dp_f = dp.to_f

    # 温度補正
    #
    # Tr = a0 + a1 * Dt + a2 * Dt^2
    tr =
      @a0 +
      @a1 * dt_f +
      @a2 * dt_f * dt_f

    # 圧力補正
    #
    # Pr =
    #   b00
    #   + bt1 * Tr
    #   + bp1 * Dp
    #   + b11 * Tr * Dp
    #   + bt2 * Tr^2
    #   + bp2 * Dp^2
    #   + b12 * Dp * Tr^2
    #   + b21 * Dp^2 * Tr
    #   + bp3 * Dp^3
    tr2 = tr * tr
    dp2 = dp_f * dp_f

    pr =
      @b00 +
      @bt1 * tr +
      @bp1 * dp_f +
      @b11 * tr * dp_f +
      @bt2 * tr2 +
      @bp2 * dp2 +
      @b12 * dp_f * tr2 +
      @b21 * dp2 * tr +
      @bp3 * dp2 * dp_f

    # Trは1/256℃単位
    @temperature = tr / 256.0

    # PrはPa単位
    @pressure = pr

    # 明らかに不正な結果は失敗扱い
    return false if @temperature < -100.0
    return false if @temperature > 150.0
    return false if @pressure < 10_000.0
    return false if @pressure > 150_000.0

    true

  rescue => e
    puts "QMP6988 read error:"
    puts e.message
    false
  end

  def temperature
    @temperature
  end

  def pressure
    @pressure
  end

  def altitude(sea_level_pressure = 101_325.0)
    return 0.0 if @pressure <= 0.0

    44_330.0 *
      (1.0 - (@pressure / sea_level_pressure) ** 0.190294957)
  end

  def address
    @addr
  end

  private

  # 16ビット符号付き整数への変換
  def signed16(value)
    value &= 0xFFFF

    if value >= 0x8000
      value - 0x10000
    else
      value
    end
  end

  # 20ビット符号付き整数への変換
  def signed20(value)
    value &= 0xFFFFF

    if value >= 0x80000
      value - 0x100000
    else
      value
    end
  end

  # データシート記載の変換式
  #
  # K = A + S * OTP / 32767
  def convert_coefficient(otp, a, s)
    a + s * otp.to_f / 32_767.0
  end

  def read_calibration
    res = @i2c.read(@addr, 25, REG_CALIBRATION)

    return false if res.nil?
    return false if res.length < 25

    c = res.bytes

    # 20ビット係数
    coe_b00 = signed20(
      (c[0] << 12) |
      (c[1] << 4)  |
      ((c[24] & 0xF0) >> 4)
    )

    coe_a0 = signed20(
      (c[18] << 12) |
      (c[19] << 4)  |
      (c[24] & 0x0F)
    )

    # 16ビット係数
    coe_bt1 = signed16((c[2]  << 8) | c[3])
    coe_bt2 = signed16((c[4]  << 8) | c[5])
    coe_bp1 = signed16((c[6]  << 8) | c[7])
    coe_b11 = signed16((c[8]  << 8) | c[9])
    coe_bp2 = signed16((c[10] << 8) | c[11])
    coe_b12 = signed16((c[12] << 8) | c[13])
    coe_b21 = signed16((c[14] << 8) | c[15])
    coe_bp3 = signed16((c[16] << 8) | c[17])

    coe_a1 = signed16((c[20] << 8) | c[21])
    coe_a2 = signed16((c[22] << 8) | c[23])

    # a0、b00は20Q4形式
    # したがって16で割って実数に戻す
    @a0  = coe_a0.to_f  / 16.0
    @b00 = coe_b00.to_f / 16.0
    
    # データシートの式
    #
    # K = A + S * OTP / 32767

    @a1 = convert_coefficient(
      coe_a1,
      -6.30e-3,
      4.30e-4
    )
    
    @a2 = convert_coefficient(
      coe_a2,
      -1.90e-11,
      1.20e-10
    )
    
    @bt1 = convert_coefficient(
      coe_bt1,
      1.00e-1,
      9.10e-2
    )
    
    @bt2 = convert_coefficient(
      coe_bt2,
      1.20e-8,
      1.20e-6
    )
    
    @bp1 = convert_coefficient(
      coe_bp1,
      3.30e-2,
      1.90e-2
    )
    
    @b11 = convert_coefficient(
      coe_b11,
      2.10e-7,
      1.40e-7
    )
    
    @bp2 = convert_coefficient(
      coe_bp2,
      -6.30e-10,
      3.50e-10
    )
    
    @b12 = convert_coefficient(
      coe_b12,
      2.90e-13,
      7.60e-13
    )
    
    @b21 = convert_coefficient(
      coe_b21,
      2.10e-15,
      1.20e-14
    )
    
    @bp3 = convert_coefficient(
      coe_bp3,
      1.30e-16,
      7.90e-17
    )
    true
    
  rescue => e
    puts "QMP6988 calibration error:"
    puts e.message
    false
  end
end

=begin
i2c = I2C.new

sensor = QMP6988.new(
  i2c,
  osr_t: :x1,
  osr_p: :x8,
  filter: 2
)

loop do
  if sensor.read
    puts "Temp : #{sensor.temperature} C"
    puts "Press: #{sensor.pressure} Pa"
    puts "Alt  : #{sensor.altitude} m"
  else
    puts "read failed"
  end

  sleep 1
end
=end
