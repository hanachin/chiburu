# frozen_string_literal: true

module RequestDelegates
  def self.definitions(count)
    source = +''
    count.times do |i|
      source << <<~RB
        class Tag#{i}
          def initialize(app)
            @app = app
          end
          def call(env)
            response = @app.call(env)
            if env["HTTP_X_FEATURE_#{i}"] == "on"
              response[1]["x-feature-#{i}"] = "yes"
            end
            response
          end
        end
      RB
    end
    source
  end

  def self.chain(count, endpoint)
    source = definitions(count)
    source << "app=#{endpoint}\n"
    count.times { |i| source << "app=Tag#{i}.new(app)\n" }
    source
  end
end

if $PROGRAM_NAME == __FILE__
  count = Integer(ARGV.fetch(0), 10)
  raise ArgumentError, 'layer count must be nonnegative' if count.negative?
  puts <<~RB
    class Basic
      def call(env)
        [200, {"content-type"=>"text/plain"}, ["ok"]]
      end
    end
  RB
  if ARGV.include?('--nested')
    print RequestDelegates.definitions(count)
    app = count.times.reduce('Basic.new') { |inner, i| "Tag#{i}.new(#{inner})" }
    puts "Chiburu.run(#{app})"
  else
    print RequestDelegates.chain(count, 'Basic.new')
    puts 'Chiburu.run(app)'
  end
end
