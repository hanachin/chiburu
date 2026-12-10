# frozen_string_literal: true
require_relative 'wat_feature_pruner'
module ChiburuPrototype
  # Specialize shared dispatch branches by a proven finite selector domain.
  # Does not infer receiver types or change calls; unknown expressions stay intact.
  class WatDomainPruner
    def parse(tokens)
      token=tokens.shift
      return token unless token=='('
      list=[]
      while tokens.first!=')'
        raise ArgumentError,'unclosed selector function' if tokens.empty?
        list << parse(tokens)
      end
      tokens.shift;list
    end
    def render(node) = node.is_a?(Array) ? '('+node.map{|n|render(n)}.join(' ')+')' : node
    def value(node, selector)
      return unless node.is_a?(Array)
      op,*args=node
      return (selector&0xffffffff) if op=='local.get' && args==[@parameter]
      return (Integer(args[0])&0xffffffff) if op=='i32.const'
      vals=args.map{|x|value(x,selector)}
      return if vals.any?(&:nil?)
      a,b=vals
      case op
      when 'i32.eq' then a==b ? 1 : 0
      when 'i32.ne' then a!=b ? 1 : 0
      when 'i32.eqz' then a==0 ? 1 : 0
      when 'i32.and' then a&b
      when 'i32.or' then a|b
      when 'i32.lt_u' then (a&0xffffffff)<(b&0xffffffff) ? 1 : 0
      when 'i32.le_u' then (a&0xffffffff)<=(b&0xffffffff) ? 1 : 0
      when 'i32.gt_u' then (a&0xffffffff)>(b&0xffffffff) ? 1 : 0
      when 'i32.ge_u' then (a&0xffffffff)>=(b&0xffffffff) ? 1 : 0
      end
    end
    def rewrite(node, domain)
      return [node] unless node.is_a?(Array)
      if node[0]=='if' && node[1].is_a?(Array) && node[1][0]!='result'
        condition=node[1];results=domain.to_h{|v|[v,value(condition,v)]}
        yes=domain.select{|v|results[v].nil? || results[v]!=0}
        no=domain.select{|v|results[v].nil? || results[v]==0}
        then_arm=node.find{|x|x.is_a?(Array)&&x[0]=='then'}
        else_arm=node.find{|x|x.is_a?(Array)&&x[0]=='else'}
        return (else_arm || ['else']).drop(1).flat_map{|x|rewrite(x,no)} if yes.empty?
        return (then_arm || ['then']).drop(1).flat_map{|x|rewrite(x,yes)} if no.empty?
        return [['if',*rewrite(condition,domain),['then',*then_arm.drop(1).flat_map{|x|rewrite(x,yes)}],*(else_arm ? [['else',*else_arm.drop(1).flat_map{|x|rewrite(x,no)}]] : [])]]
      elsif node[0]=='select' && node.length==4
        choices=domain.map{|v|value(node[3],v)}
        return rewrite(node[1],domain) if choices.all?{|v|!v.nil? && v!=0}
        return rewrite(node[2],domain) if choices.all?{|v|v==0}
      end
      [node.flat_map{|x|rewrite(x,domain)}]
    end
    # Call sites are inspected after function reachability pruning. A selector
    # that is not a literal, an exported selector function or an escaped function
    # reference prevents narrowing. This works for other shared helpers too.
    def call_domain(wat, function, argument: 0)
      tokens=WatFeaturePruner.new.tokens(wat)
      tree=parse(tokens)
      values=[];unknown=false
      visit=lambda do |node|
        next unless node.is_a?(Array)
        if node[0]=='func' && node[1]==function && node.any?{|n|n.is_a?(Array) && n[0]=='export'}
          unknown=true
        elsif node[0]=='ref.func' && node[1]==function
          unknown=true
        elsif %w[call return_call].include?(node[0]) && node[1]==function
          selector=node[argument+2]
          if selector.is_a?(Array) && selector[0]=='i32.const'
            values << Integer(selector[1])
          else
            unknown=true
          end
        end
        node.each{|child|visit.call(child) if child.is_a?(Array)}
      end
      visit.call(tree)
      unknown ? nil : values.uniq.sort
    end
    def prune(wat, function, parameter, domain)
      start=wat.index('(func '+function+' ')
      return wat unless start
      depth=0;finish=nil
      wat[start..].each_char.with_index do |c,n|
        depth+=1 if c=='(';depth-=1 if c==')'
        if depth==0;finish=start+n;break;end
      end
      raise ArgumentError,'unclosed selector function' unless finish
      @parameter=parameter
      tokens=WatFeaturePruner.new.tokens(wat[start..finish])
      tree=parse(tokens)
      raise ArgumentError,'unexpected selector function tokens' unless tokens.empty?
      wat[0...start]+render(rewrite(tree,domain).fetch(0))+wat[(finish+1)..]
    end
  end
end
