---- MODULE NativeTransferDrops ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* unwind_drops::compact walks backwards from a transfer. An unconditional
\* transfer discards values below its label results. A fallthrough path
\* needs an exact stack height. A br_if also consumes its condition.
VARIABLES arity,pushes,kind,done
vars == <<arity,pushes,kind,done>>
Init == /\ arity \in 0..2 /\ pushes \in 0..3
        /\ kind \in {"br","return","table","conditional","fallthrough"} /\ done=FALSE
Next == \/ /\ ~done /\ done'=TRUE /\ UNCHANGED <<arity,pushes,kind>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Conditional == kind \in {"conditional","fallthrough"}
Needed == arity+Bit(kind \in {"conditional","table"})
Remove == (~Conditional \/ Fault="fallthrough") /\
          (pushes>=Needed \/ Fault="label")
Inputs(omit) == <<4,5,6>> \o (IF omit THEN <<9>> ELSE <<>>) \o [i \in 1..pushes |-> i]
Observed(s) == IF Conditional THEN s ELSE SubSeq(s,Len(s)-Needed+1,Len(s))
Parity == done => Observed(Inputs(FALSE))=Observed(Inputs(Remove))
Report == done => Pair("unwind-drops",1,Bit(~Remove),1,Bit(~Remove),<<arity,pushes,Needed>>)
====
