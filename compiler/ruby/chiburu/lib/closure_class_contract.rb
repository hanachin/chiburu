# frozen_string_literal: true
require_relative 'closure_values'
require_relative 'app_keyword_entry'

module ChiburuPrototype
  module ClosureClassContract
    def closure_class_contract!
      return if @closure_classes_registered
      ids = ClosureValues::CLASS_IDS
      ids.each do |name, id|
        if @classes.key?(name)
          raise Unsupported, "Closure requires sealed builtin #{name}" unless @classes[name]['builtin'] && !@classes[name]['reopened']
          if name=='StandardError' && @classes[name]['id']!=id
            collision=@classes.find{|other,value|other!=name && value['id']==id}
            raise Unsupported,"Closure class ID #{id} conflicts with #{collision.first}" if collision
            previous=@classes[name]['id'];@classes[name]['id']=id
            @classes.each_value{|value|value['super']=id if value['super']==previous}
            @graph_standard_error_reserved=true
          end
          next
        end
        collision = @classes.find { |other, value| other != name && value['id'] == id }
        raise Unsupported, "Closure class ID #{id} conflicts with #{collision.first}" if collision
        @classes[name] = { 'id' => id, 'builtin' => true }
      end
      raise Unsupported, 'RuntimeError class contract requires ID 10' unless @classes['RuntimeError']['id'] == 10
      @classes['Proc']['super'] = 1
      @classes['Exception']['super'] = 1
      @classes['StandardError']['super'] = @classes['Exception']['id']
      %w[RuntimeError ArgumentError LocalJumpError].each { |name| @classes[name]['super'] = @classes['StandardError']['id'] }
      @classes['UncaughtThrowError'] ||= {'id'=>@classes.values.map{|entry|entry['id']}.max+1,'super'=>@classes['ArgumentError']['id'],'builtin'=>true}
      @classes['Kernel']['super'] = 1
      @closure_classes_registered = true
    end

  end

end
