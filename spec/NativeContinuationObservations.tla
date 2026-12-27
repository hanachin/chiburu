---- MODULE NativeContinuationObservations ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* Values are nil, false and two distinct truthy identities. Two uses may
\* follow copies or ordinary returns. Exact includes capture and escape.
Values == 0..3
Uses == {"truth","nil","exact"}
Observe(v,u) == CASE u="truth" -> Bit(v>=2) [] u="nil" -> Bit(v=0) [] OTHER -> v
VARIABLES a,b,local,caller,need,done
vars == <<a,b,local,caller,need,done>>
Init ==
    /\ a \in Values /\ b \in Values
    /\ local \in SUBSET Uses /\ caller \in SUBSET Uses
    /\ need = local /\ done = FALSE
Propagate ==
    /\ ~done
    /\ need' = (IF Fault="caller" THEN need ELSE need \cup caller)
    /\ done' = TRUE /\ UNCHANGED <<a,b,local,caller>>
Next == Propagate \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Representative(v) ==
    CASE "exact" \in need /\ Fault # "escape" -> v
      [] "nil" \in need /\ v=0 /\ Fault # "false-is-nil" -> 0
      [] "truth" \in need -> IF v>=2 THEN 2 ELSE 1
      [] "nil" \in need -> 2
      [] OTHER -> 0
Shared == Representative(a)=Representative(b)
Parity == done =>
    /\ need = local \cup caller
    /\ \A v \in {a,b}, u \in local \cup caller :
          Observe(IF Shared THEN Representative(a) ELSE v,u) = Observe(v,u)
    /\ Shared = (\A u \in local \cup caller : Observe(a,u)=Observe(b,u))
Report == done => Measure("observation","continuations",1+Bit(a#b),1+Bit(~Shared),
                          <<a,b,Bit("truth" \in need),Bit("nil" \in need),Bit("exact" \in need)>>)
====
