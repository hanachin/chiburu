---- MODULE NativeBoxedPredicate ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* predicates::compact: replace const yes, const no, get, load64,
\* wrap, const k, eq, select with get, load64, wrap. Consumers must
\* either drop the box or compare against the separating threshold.
VARIABLES k,v,use,other,room,calls,done
vars == <<k,v,use,other,room,calls,done>>
Init ==
    /\ k \in {1,8192,1073741824} /\ v \in {1,8192}
    /\ use \in {"gt","le","drop"} /\ other \in {"escape","gt"}
    /\ room \in {4,8} /\ calls \in {1,8} /\ done = FALSE
Next == \/ /\ ~done /\ done' = TRUE /\ UNCHANGED <<k,v,use,other,room,calls>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Rewrite == other # "escape" \/ Fault = "escape"
Compare(b) == CASE use = "gt" -> b > 2 [] use = "le" -> b <= 2 [] OTHER -> FALSE
Before == <<room<8,Compare(IF v=k THEN 4 ELSE 0)>>
After == IF ~Rewrite THEN Before ELSE
    <<room < (IF Fault = "narrow" THEN 4 ELSE 8),
      CASE use = "gt" -> v=k [] use = "le" -> IF Fault = "sense" THEN v=k ELSE v#k
        [] OTHER -> FALSE>>
Parity == done => Before = After /\ (Rewrite => other # "escape")
\* One drop site or a threshold test plus calls-1 threshold sites.
Report == done /\ Rewrite =>
    LET tests == IF use = "drop" THEN calls-1 ELSE calls
    IN Pair("boxed-predicate",Lit(4)+Lit(0)+Lit(k)+2+tests*Lit(2),tests*Lit(k),
            5,0,<<k,tests>>)
====
