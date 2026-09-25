class Echo
  def call(argv)
    while (s = gets)
      puts s
    end
  end
end

app = Echo.new
Chiburu.focus
Chiburu.run(app)
