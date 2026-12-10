---- MODULE NativeActivationCycles ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES stack, rid, receiver, cursor, found, done
Vars == <<stack,rid,receiver,cursor,found,done>>
Receivers == {"saved-0","saved-1","local","abstract"}
Saved(v) == v \in {"saved-0","saved-1"}
Same(entry) == entry.rid=rid /\ ~(Saved(entry.receiver) /\ Saved(receiver) /\ entry.receiver#receiver)
Reference == \E i \in 1..Len(stack): Same(stack[i])
Init ==
 /\ stack \in UNION { [1..n -> [rid: 0..1, receiver: Receivers]] : n \in 0..3 }
 /\ rid \in 0..1 /\ receiver \in Receivers /\ cursor=1 /\ found=FALSE /\ done=FALSE
Scan ==
 /\ ~done /\ cursor<=Len(stack)
 /\ found'=(found \/ (stack[cursor].rid=rid /\
       (IF Fault="reject-chain" THEN TRUE
       ELSE IF Fault="skip-saved" /\ Saved(receiver) THEN FALSE
       ELSE ~(Saved(stack[cursor].receiver) /\ Saved(receiver) /\ stack[cursor].receiver#receiver))))
 /\ cursor'=cursor+1 /\ UNCHANGED <<stack,rid,receiver,done>>
Finish == /\ ~done /\ cursor>Len(stack) /\ done'=TRUE
 /\ UNCHANGED <<stack,rid,receiver,cursor,found>>
Spec == Init /\ [][Scan \/ Finish \/ (done /\ UNCHANGED Vars)]_Vars /\ WF_Vars(Scan) /\ WF_Vars(Finish)
Parity == done => found=Reference
EventuallyDone == <>done
====
