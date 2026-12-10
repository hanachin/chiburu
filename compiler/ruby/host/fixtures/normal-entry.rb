class NormalEntryApp
  def call(env)
    [200,{'content-type'=>'text/plain'},[env['REQUEST_METHOD']+':'+env['rack.input'].read]]
  end
end
Chiburu.run(NormalEntryApp.new)
