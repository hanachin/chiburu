# frozen_string_literal: true
module ChiburuWIT
  # Literal i32 conditions have no Ruby lookup, allocation or exception
  # effects. Only anonymous ifs without branch instructions may disappear;
  # labels and numeric branch depths therefore keep their original meaning.
  class NativeGuardFold
    EMPTY=[].freeze
    BINARY=%w[i32_eq i32_ne i32_lt_s i32_lt_u i32_le_s i32_le_u i32_gt_s i32_gt_u i32_ge_s i32_ge_u i32_and i32_or i32_xor i32_add i32_sub i32_mul].freeze
    attr_reader :counts
    def initialize
      @counts={'folded'=>0,'branch_barriers'=>0}
    end
    def signed(n) = n>=0x80000000 ? n-0x100000000 : n
    def value(node)
      return unless node.is_a?(Hash)
      op=node['op'];args=node.fetch('arguments',EMPTY);children=node.fetch('children',EMPTY)
      return args[0]&0xffffffff if op=='i32_const' && args.size==1 && args[0].is_a?(Integer) && children.empty?
      if op=='i32_eqz' && children.size==1
        a=value(children[0]);return a && (a==0 ? 1 : 0)
      end
      return unless BINARY.include?(op) && children.size==2 && args.empty?
      a=value(children[0]);return if a.nil?
      b=value(children[1]);return if b.nil?
      case op
      when 'i32_eq' then a==b ? 1 : 0
      when 'i32_ne' then a!=b ? 1 : 0
      when 'i32_lt_s' then signed(a)<signed(b) ? 1 : 0
      when 'i32_le_s' then signed(a)<=signed(b) ? 1 : 0
      when 'i32_gt_s' then signed(a)>signed(b) ? 1 : 0
      when 'i32_ge_s' then signed(a)>=signed(b) ? 1 : 0
      when 'i32_lt_u' then a<b ? 1 : 0
      when 'i32_le_u' then a<=b ? 1 : 0
      when 'i32_gt_u' then a>b ? 1 : 0
      when 'i32_ge_u' then a>=b ? 1 : 0
      when 'i32_and' then a&b
      when 'i32_or' then a|b
      when 'i32_xor' then a^b
      when 'i32_add' then (a+b)&0xffffffff
      when 'i32_sub' then (a-b)&0xffffffff
      when 'i32_mul' then (a*b)&0xffffffff
      end
    end
    def branches?(nodes)
      nodes.any? do |n|
        %w[br br_if br_table].include?(n['op']) || branches?(n.fetch('children',EMPTY)) ||
          n.fetch('bodies',EMPTY).any?{|body|branches?(body)}
      end
    end
    def nodes(nodes)
      output=nil;i=0
      while i<nodes.length
        original=nodes[i];changed=original
        children=original.fetch('children',EMPTY);bodies=original.fetch('bodies',EMPTY)
        if original['op']=='if' && original.fetch('arguments',EMPTY).empty? && children.size==1 &&
            !(condition=value(children[0])).nil?
          if branches?(bodies.flatten(1))
            @counts['branch_barriers']+=1
          else
            chosen=nodes(bodies.fetch(condition==0 ? 1 : 0,EMPTY))
            output ||= nodes[0...i]
            output.concat(chosen);@counts['folded']+=1;i+=1;next
          end
        end
        new_children=nodes(children)
        new_bodies=nil
        bodies.each_with_index do |body,index|
          result=nodes(body)
          if !result.equal?(body)
            new_bodies ||= bodies.dup;new_bodies[index]=result
          end
        end
        unless new_children.equal?(children) && new_bodies.nil?
          changed=original.merge('children'=>new_children,'bodies'=>new_bodies || bodies)
        end
        output ||= nodes[0...i] unless changed.equal?(original)
        output<<changed if output
        i+=1
      end
      output || nodes
    end
    def field(record)
      body=record.fetch('body');changed=nodes(body)
      changed.equal?(body) ? record : record.merge('body'=>changed)
    end
  end
end
