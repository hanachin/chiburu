---- MODULE NativeTextRegexp ----
EXTENDS Integers, Sequences, FiniteSets
CONSTANT Fault
VARIABLES subject, pattern, transform, valid, observed, phase
Vars == <<subject, pattern, transform, valid, observed, phase>>

A == 65
B == 66
Lead == 195
Trail == 169
Texts == {<<>>, <<A>>, <<B,A>>, <<A,B>>, <<Lead,Trail>>, <<A,Lead,Trail,B>>,
          <<Lead>>, <<Trail>>, <<Lead,A>>}
Patterns == {{<<A>>}, {<<A,B>>}, {<<A>>, <<B,A>>}}
Legal(t) ==
    \A i \in 1..Len(t):
        CASE t[i] = Lead -> IF i < Len(t) THEN t[i+1] = Trail ELSE FALSE
          [] t[i] = Trail -> IF i > 1 THEN t[i-1] = Lead ELSE FALSE
          [] OTHER -> TRUE
Matches(t, words) ==
    \E w \in words: \E start \in 1..(Len(t)-Len(w)+1):
        SubSeq(t,start,start+Len(w)-1) = w
CharacterTail(t) == IF Len(t) = 0 THEN t ELSE
    IF t[1] = Lead THEN SubSeq(t,3,Len(t)) ELSE Tail(t)
View(t, op) == CASE op = "character" -> CharacterTail(t)
                [] op = "byte" -> IF Len(t) = 0 THEN t ELSE Tail(t)
                [] OTHER -> t
Result(t, words) == IF ~Legal(t) THEN "invalid" ELSE IF Matches(t,words) THEN "match" ELSE "no-match"
Init == /\ subject \in Texts /\ pattern \in Patterns
        /\ transform \in {"copy","character","byte"}
        /\ valid = Legal(subject) /\ observed = "pending" /\ phase = "input"
Run ==
    LET text == View(subject,transform)
        proof == valid /\ (transform # "byte" \/ Fault = "byte-slice-valid")
        matched == IF Fault = "start-only"
                   THEN \E w \in pattern: IF Len(w) > Len(text) THEN FALSE ELSE SubSeq(text,1,Len(w)) = w
                   ELSE Matches(text,pattern)
    IN /\ phase = "input" /\ phase' = "done"
       /\ observed' = IF proof \/ Legal(text) \/ Fault = "ignore-encoding"
                       THEN (IF matched THEN "match" ELSE "no-match") ELSE "invalid"
       /\ UNCHANGED <<subject,pattern,transform,valid>>
Next == Run \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => observed = Result(View(subject,transform),pattern)
EventuallyDone == <>(phase = "done")
====
