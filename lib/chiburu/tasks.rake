require_relative "tasks"
Chiburu::Tasks.new(root: File.dirname(File.expand_path(Rake.application.rakefile)))
