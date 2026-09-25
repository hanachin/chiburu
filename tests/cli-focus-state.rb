class CapturedCLI
  def initialize
    @label = "saved"
    @values = [["猫"], 7]
    @number = 0
    while @number < 50
      @number += 1
    end
  end

  def call(argv)
    puts @label
    puts @values
    puts @number
    puts argv
  end

  def unreachable
    "unused"
  end
end

app = CapturedCLI.new
Chiburu.focus
Chiburu.run(app)
