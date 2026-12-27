---- MODULE NativeHandlerInputs ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* Two producers reach the same rescue, each with a scalar and a message.
\* A private frozen copy can be reachable indirectly through a field.
Edges == 1..2
VARIABLES arrived,first,inputs,errors,roots,fresh,alias,retired,done
vars == <<arrived,first,inputs,errors,roots,fresh,alias,retired,done>>
Init ==
    /\ arrived={} /\ first=0 /\ retired={} /\ done=FALSE
    /\ inputs=[i \in Edges |-> 0] /\ errors=inputs
    /\ roots \in SUBSET Edges /\ fresh \in SUBSET Edges /\ alias \in BOOLEAN
Arrive(i) ==
    /\ ~done /\ i \in Edges \ arrived
    /\ arrived'=arrived \cup {i}
    /\ first'=(IF first=0 THEN i ELSE first)
    /\ inputs'=[inputs EXCEPT ![i]=10*i]
    /\ errors'=[errors EXCEPT ![i]=IF Fault="overwrite" THEN inputs'[i] ELSE 20+i]
    /\ UNCHANGED <<roots,fresh,alias,retired,done>>
Reachable == roots \cup (IF alias /\ 1 \in roots THEN {2} ELSE {})
Release ==
    /\ ~done /\ (arrived=Edges \/ (Fault="early" /\ first#0))
    /\ retired'=(IF Fault="old" THEN Edges ELSE fresh) \
                 (IF Fault="field" THEN roots ELSE Reachable)
    /\ done'=TRUE
    /\ UNCHANGED <<arrived,first,inputs,errors,roots,fresh,alias>>
Next == (\E i \in Edges : Arrive(i)) \/ Release \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Parity == done =>
    /\ arrived=Edges
    /\ retired \subseteq fresh /\ retired \cap Reachable={}
    /\ \A i \in Edges : <<inputs[i],errors[i]>> = <<10*i,20+i>>
Report == done =>
    /\ Measure("handler-inputs","handlers",2,1,<<first>>)
    /\ Measure("handler-inputs","frozen",2,2-Cardinality(retired),<<first,Bit(alias),Cardinality(roots)>>)
====
