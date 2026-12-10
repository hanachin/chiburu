# frozen_string_literal: true
module ChiburuPrototype
  module ReceiverLiveness
    # Conservative register liveness for fact storage only. Unknown and packed
    # layouts read the whole frame. RITE and runtime register IDs are unchanged.
    def live_fact_inputs(record)
      @live_fact_inputs ||= {}
      @live_fact_inputs[record['id']] ||= begin
        all=(0...record['nregs']).to_a
        ins=record['instructions'];live=Array.new(ins.length){[]}
        effects=ins.map do |i|
          op=i['op'];a,b,c=i['args']
          uses=i['args'].select{|x|x.is_a?(Integer) && all.include?(x)}
          defs=%w[ENTER NOP DEBUG JMP JMPIF JMPNOT JMPNIL JMPUW SETIV SETGV SETCV SETSV SETUPVAR RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE BREAK STOP RAISEIF KEYEND].include?(op) ? [] : [a].compact
          if %w[SEND0 SSEND0].include?(op)
            uses |= [a,0]
          elsif GenericReachability::SENDS.include?(op)
            uses=(c && c<15 ? (a..(a+c+1)).to_a : all) | [0]
          elsif op=='BLKCALL';uses=b && b<15 ? (a..(a+b)).to_a : all
          elsif %w[GETIDX GETIDX0 SETIDX ADD SUB MUL DIV EQ LT LE GT GE STRCAT].include?(op);uses |= [a,a+1,a+2]
          elsif op=='ARRAY';uses |= (a...(a+b)).to_a
          elsif op=='ARRAY2';uses |= (b...(b+c)).to_a
          elsif op=='HASH';uses |= (a...(a+2*b)).to_a
          elsif %w[BLOCK LAMBDA ARGARY ARYPUSH ARYCAT ARYSPLAT HASHADD HASHCAT APOST].include?(op);uses=all
          elsif !(%w[MOVE LOADL LOADI8 LOADI16 LOADI32 LOADINEG LOADSYM LOADNIL LOADSELF LOADTRUE LOADFALSE STRING GETIV GETGV GETCV GETSV GETCONST GETUPVAR SETIV SETGV SETCV SETSV SETUPVAR ENTER NOP DEBUG JMP JMPIF JMPNOT JMPNIL JMPUW RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE BREAK STOP RAISEIF KEYEND].include?(op) || op.start_with?('LOADI_'))
            uses=all
            defs=[]
          end
          [uses & all,defs]
        end
        loop do
          changed=false
          (ins.length-1).downto(0) do |n|
            use,defs=effects[n];out=successors(record,n).flat_map{|d|live[d]}.uniq
            value=(use | (out-defs)).sort
            if value!=live[n];live[n]=value;changed=true;end
          end
          break unless changed
        end
        live
      end
    end
  end
end
