class StaticStringCaseVariants
  def call(env)
    source = env['PATH_INFO'].to_s.b
    capital = source.capitalize
    swapped = source.swapcase
    capital_edit = source.clone
    swap_edit = source.dup
    capital_nil = capital_edit.capitalize!.nil?
    swap_nil = swap_edit.swapcase!.nil?
    freeze_result = begin
      source.dup.freeze.clone.capitalize!
      'changed'
    rescue FrozenError
      'frozen'
    end
    [200, {}, [[source, capital, swapped, capital_edit, swap_edit,
               capital_nil.to_s, swap_nil.to_s, freeze_result].join('|')]]
  end
end
Chiburu.run StaticStringCaseVariants.new
