# frozen_string_literal: true
module ChiburuPrototype
  # Dependency closure for the generated, direct-call-only WAT dialect.
  # Strings/comments never supply dependencies. Keep the external ABI roots.
  class WatFeaturePruner
    attr_reader :manifest
    def tokens(source)
      encoding=source.encoding;source=source.b
      out=[];i=0
      while i<source.length
        pair=source[i,2];c=source[i]
        if pair==';;'
          i=source.index("\n",i) || source.length
        elsif pair=='(;'
          depth=1;i+=2
          while i<source.length && depth>0
            if source[i,2]=='(;';depth+=1;i+=2
            elsif source[i,2]==';)';depth-=1;i+=2
            else;i+=1;end
          end
          raise ArgumentError,'unclosed WAT comment' unless depth.zero?
        elsif c=='"'
          i+=1;closed=false
          while i<source.length
            if source[i]=='\\';i+=2
            elsif source[i]=='"';i+=1;closed=true;break
            else;i+=1;end
          end
          raise ArgumentError,'unclosed WAT string' unless closed
        elsif c=='(' || c==')'
          out<<c;i+=1
        elsif c.match?(/\s/)
          i+=1
        else
          j=i;j+=1 while j<source.length && !source[j].match?(/[\s()";]/)
          raise ArgumentError,'invalid WAT token' if j==i
          out<<source[i...j];i=j
        end
      end
      out.each{|token|token.force_encoding(encoding)}
    end
    def prune(source)
      encoding=source.encoding;source=source.b
      # Slice top-level module fields while accounting for strings and comments.
      fields=[];depth=0;start=nil;quoted=false;escape=false;line=false;comment=0;i=0
      while i<source.length
        c=source[i];pair=source[i,2]
        if line
          line=false if c=="\n"
        elsif quoted
          if escape;escape=false
          elsif c=='\\';escape=true
          elsif c=='"';quoted=false;end
        elsif comment>0
          if pair=='(;';comment+=1;i+=1
          elsif pair==';)';comment-=1;i+=1;end
        elsif pair==';;';line=true;i+=1
        elsif pair=='(;';comment=1;i+=1
        elsif c=='"';quoted=true
        elsif c=='('
          start=i if depth==1
          depth+=1
        elsif c==')'
          depth-=1
          fields<<source[start..i] if depth==1 && start
        end
        i+=1
      end
      raise ArgumentError,'malformed WAT module' unless depth.zero? && !quoted && comment.zero?
      parsed=fields.map{|field|[field,tokens(field)]}
      flat=parsed.flat_map(&:last)
      raise ArgumentError,'feature pruner requires direct calls without tables' if (flat & %w[call_indirect return_call_indirect call_ref return_call_ref table elem start]).any?
      refs=lambda{|ts|ts.each_cons(2).filter_map{|a,b|b if %w[call return_call ref.func func].include?(a) && b.start_with?('$')}}
      named={};roots=[]
      parsed.each do |field,ts|
        if ts[1]=='func' && ts[2]&.start_with?('$')
          name=ts[2];raise ArgumentError,'duplicate WAT function' if named.key?(name)
          named[name]=[field,refs.call(ts).reject{|n|n==name}]
          roots<<name if ts.include?('export')
        else
          roots.concat(refs.call(ts))
        end
      end
      reached={};queue=roots.uniq
      until queue.empty?
        name=queue.shift;next if reached[name]
        reached[name]=true;queue.concat(named[name][1]) if named[name]
      end
      removed=named.keys.reject{|name|reached[name]}
      @manifest={'retained_functions'=>named.keys-removed,'removed_functions'=>removed,'roots'=>roots.uniq,'rule'=>'direct-call dependency closure from every exported/unnamed function and non-function field; imports retained'}
      ("(module\n"+parsed.reject{|_,ts|ts[1]=='func' && removed.include?(ts[2])}.map(&:first).join("\n")+"\n)\n").force_encoding(encoding)
    end
  end
end
