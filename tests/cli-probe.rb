class CLIProbe
  def call(argv)
    mode = argv[0]
    if mode == "argv"
      argv.each { |value| puts value }
    elsif mode == "puts"
      puts
      puts nil, "", "one\n", 42, ["two", ["three"]]
    elsif mode == "raw"
      while (line = Host.read("stdin://"))
        Host.write("stdout://", line)
      end
    elsif mode == "bad-url"
      Host.read("missing://")
    elsif mode == "bad-write"
      Host.write("stdout://", 1)
    elsif mode == "raise"
      raise "probe failure"
    elsif mode == "rescue"
      begin
        Host.read("missing://")
      rescue RuntimeError
        puts "rescued"
      end
    else
      while (line = gets)
        puts line
      end
    end
  end
end

app = CLIProbe.new
Chiburu.focus
Chiburu.run(app)
