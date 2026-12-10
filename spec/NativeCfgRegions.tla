---- MODULE NativeCfgRegions ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES outerLimit, innerLimit, cut, outer, inner, pc, lexical, events, emitted
Vars == <<outerLimit,innerLimit,cut,outer,inner,pc,lexical,events,emitted>>

Init == /\ outerLimit \in 0..2 /\ innerLimit \in 0..2 /\ cut \in BOOLEAN
        /\ outer = 0 /\ inner = 0 /\ pc = "outer" /\ lexical = pc
        /\ events = <<>> /\ emitted = <<>>

Target == CASE pc = "outer" -> IF outer = outerLimit THEN "done" ELSE "inner"
            [] pc = "inner" -> IF inner = innerLimit THEN "advance" ELSE "effect"
            [] pc = "effect" -> IF cut /\ outer = 1 THEN "done" ELSE "inner"
            [] pc = "advance" -> "outer"
            [] OTHER -> "done"

Scopes == CASE lexical = "outer" -> <<"done","outer","inner">>
            [] lexical = "inner" -> <<"done","outer","advance","inner","effect">>
            [] lexical = "effect" -> <<"done","outer","advance","inner">>
            [] lexical = "advance" -> <<"done","outer">>
            [] OTHER -> <<>>
Destination == CASE Fault = "outer-resume" /\ lexical = "advance" -> "done"
                 [] Fault = "inner-resume" /\ lexical = "effect" /\ Target = "inner" -> "outer"
                 [] Fault = "early-exit" /\ lexical = "effect" /\ Target = "done" -> "advance"
                 [] OTHER -> Target

Next == IF pc = "done" THEN UNCHANGED Vars ELSE
          /\ pc' = Target
          /\ lexical' = IF Destination \in {Scopes[i] : i \in 1..Len(Scopes)}
                        THEN Destination ELSE "unbound"
          /\ outer' = outer + (IF pc = "advance" THEN 1 ELSE 0)
          /\ inner' = CASE pc = "advance" -> 0
                         [] pc = "effect" -> inner + 1
                         [] OTHER -> inner
          /\ events' = IF pc = "effect" THEN Append(events, <<outer,inner>>) ELSE events
          /\ emitted' = IF lexical = "effect" /\ Fault # "drop-effect"
                        THEN Append(emitted, <<outer,inner>>) ELSE emitted
          /\ UNCHANGED <<outerLimit,innerLimit,cut>>

Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ pc = lexical /\ events = emitted
EventuallyDone == <>(pc = "done")
====
