---- MODULE NativeRubyReaders ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* read_predicates and call_operands. Cache the expression (not its
\* answer) after verifying dispatch. A subclass with an effectful
\* getter can change the value and invalidate a skipped second read.
VARIABLES old,now,override,values,guard,done
vars == <<old,now,override,values,guard,done>>
Init == /\ old \in 0..3 /\ now \in 0..3 /\ override \in BOOLEAN
        /\ values \in SUBSET (0..3) /\ now \in values /\ guard \in BOOLEAN
        /\ done=FALSE
Next == \/ /\ ~done /\ done'=TRUE /\ UNCHANGED <<old,now,override,values,guard>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Test(n) == n>=1 /\ n<3
Raw == <<guard /\ Test(now), IF override /\ guard THEN 1+Bit(now>=1) ELSE 0>>
CanRead == ~override \/ Fault="dispatch"
Results == {Test(v) : v \in values}
Uniform == Cardinality(Results)=1
Fold == Uniform \/ Fault="sample"
Answer == CASE Fault="stale" -> Test(old)
            [] Fold -> Test(CHOOSE v \in values : TRUE)
            [] OTHER -> Test(now)
Optimized == IF CanRead THEN <<guard /\ Answer,0>> ELSE Raw
Parity == done => Raw=Optimized
Report == done =>
    LET f == <<old,now,Bit(guard),Bit(override),Cardinality(values)>>
        calls == IF guard THEN 1+Bit(now>=1) ELSE 0
    IN /\ Measure("read-predicate","getter-sends",calls,IF CanRead THEN 0 ELSE calls,f)
       /\ Measure("read-predicate","runtime-tests",calls,IF CanRead /\ Fold THEN 0 ELSE calls,f)
====
