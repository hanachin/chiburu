---- MODULE NativeRequestIndex ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* Closed request contract. Slot 1 is required; slot 2 is optional.
\* Wire addresses are positive even for empty strings. Keys 1 and 2
\* have equal length. Key 3 is forbidden.
VARIABLES wire, text, slot, pc, valid, target
vars == <<wire,text,slot,pc,valid,target>>
Init ==
    /\ wire \in {<<>>,<<1>>,<<1,2>>,<<2,1>>,<<1,1>>,<<2>>,<<1,3>>}
    /\ text \in BOOLEAN /\ slot = <<0,0>> /\ pc=1 /\ valid=TRUE /\ target \in 1..2
Done == pc>Len(wire) \/ ~valid
Scan ==
    /\ ~Done
    /\ LET k == wire[pc]
           accept == k<=2 /\ (Fault="duplicate" \/ slot[k]=0)
       IN /\ valid'=accept
          /\ slot'=IF accept THEN [slot EXCEPT ![k]=IF Fault="empty" /\ k=2 THEN 0 ELSE pc]
                   ELSE slot
    /\ pc'=pc+1 /\ UNCHANGED <<wire,text,target>>
Next == Scan \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Allowed == wire \in {<<1>>,<<1,2>>,<<2,1>>}
Present == {i \in DOMAIN wire : wire[i]=target}
Lookup == IF Present={} THEN 0 ELSE CHOOSE i \in Present : TRUE
Parity == Done =>
    /\ Allowed=(valid /\ (Fault="optional" \/ slot[1]#0))
    /\ (Allowed => slot[target]=Lookup)
Report == Done /\ Allowed =>
    LET f == <<target,Bit(text)>> \o wire
    IN /\ Measure("request-index","name-comparisons-per-lookup",
               IF Present={} THEN Len(wire) ELSE Lookup,0,f)
       /\ Measure("request-index","slot-bytes",0,IF text THEN 16 ELSE 8,f)
====
