---- MODULE NativeInputEach ----
EXTENDS Integers, Sequences, FiniteSets
CONSTANT Fault
VARIABLES body, start, mode, action, stop, cursor, lines, completion
Vars == <<body,start,mode,action,stop,cursor,lines,completion>>
Bodies == UNION {[1..n -> {10,65,255}] : n \in 0..3}
RECURSIVE End(_, _)
End(b, p) == IF p=Len(b) THEN p ELSE IF b[p+1]=10 THEN p+1 ELSE End(b,p+1)
After(b, p, op) == IF op="skip" THEN End(b,p) ELSE IF op="rewind" THEN 0 ELSE p
RECURSIVE Expected(_, _, _, _, _)
RECURSIVE Position(_, _, _, _, _)
Expected(b, p, how, op, n) ==
  IF p=Len(b) THEN <<>> ELSE
    LET e == End(b,p)
        line == SubSeq(b,p+1,e)
    IN IF how#"normal" /\ n=1 THEN <<line>>
       ELSE <<line>> \o Expected(b,After(b,e,op),how,op,n-1)
Position(b, p, how, op, n) ==
  IF p=Len(b) THEN p ELSE
    LET after == After(b,End(b,p),op)
    IN IF how#"normal" /\ n=1 THEN after
       ELSE Position(b,after,how,op,n-1)
Init == /\ body \in Bodies /\ start \in 0..Len(body)
        /\ mode \in {"normal","break","raise"} /\ stop \in 1..3
        /\ action \in {"none","skip","rewind"}
        /\ action="rewind" => (mode#"normal" /\ stop=1)
        /\ cursor=start /\ lines = <<>> /\ completion="pending"
Advance == /\ completion="pending" /\ UNCHANGED <<body,start,mode,action,stop>>
  /\ IF cursor=Len(body)
     THEN /\ completion'="normal" /\ UNCHANGED lines
          /\ cursor'=IF Fault="reset-cursor" THEN 0 ELSE cursor
     ELSE LET e == End(body,cursor)
              last == mode#"normal" /\ Len(lines)+1=stop
              limit == IF Fault="omit-newline" /\ body[e]=10 THEN e-1 ELSE e
          IN /\ lines'=Append(lines,SubSeq(body,cursor+1,limit))
             /\ completion'=IF last THEN mode ELSE "pending"
             /\ cursor'=IF last /\ Fault="advance-after-block" THEN cursor ELSE
                         IF Fault="drop-callback-cursor" THEN e ELSE After(body,e,action)
Spec == Init /\ [][Advance \/ (completion#"pending" /\ UNCHANGED Vars)]_Vars /\ WF_Vars(Advance)
Parity == completion#"pending" =>
  LET expected == Expected(body,start,mode,action,stop)
  IN /\ lines=expected /\ cursor=Position(body,start,mode,action,stop)
     /\ completion=IF mode#"normal" /\ Len(expected)=stop THEN mode ELSE "normal"
EventuallyDone == <>(completion#"pending")
====
