------------------------- MODULE NativeReturnRegion -------------------------
EXTENDS Integers, Sequences
CONSTANT Bug
VARIABLES selected, hostResult, frozen, writes, alias, done, result
vars == <<selected, hostResult, frozen, writes, alias, done, result>>
Outcome(value, calls, state) == [value |-> value, calls |-> calls, state |-> state]
Init == /\ selected \in BOOLEAN /\ hostResult \in {"nil", "text", "raise", "invalid"}
        /\ frozen \in BOOLEAN /\ writes \in BOOLEAN /\ alias \in BOOLEAN
        /\ done = FALSE /\ result = Outcome("pending", <<>>, FALSE)
Local == IF selected THEN hostResult ELSE "nil"
Effects == IF selected THEN <<"inner-host">> ELSE <<>>
Normal(value) == value \in {"nil", "text"}
Caller(value, calls, state, identity, immutable) ==
    CASE Normal(value) ->
           Outcome(IF identity THEN "aliased" ELSE IF immutable THEN "frozen" ELSE value,
                   Append(calls, "success"), state)
      [] value = "raise" -> Outcome(value, Append(calls, "rescue"), state)
      [] OTHER -> Outcome(value, calls, state)
Reference == Caller(Local, Effects, writes, alias, frozen)
Admitted == /\ (~writes \/ Bug = "discard-write")
            /\ (~frozen \/ Bug = "lose-frozen") /\ (~alias \/ Bug = "lose-alias")
Run == /\ ~done /\ done' = TRUE
       /\ result' = IF Admitted
                    THEN Caller(IF Bug = "swallow-error" /\ Local = "raise" THEN "nil" ELSE Local,
                           IF Bug = "drop-host" THEN <<>> ELSE Effects, FALSE, FALSE, FALSE)
                    ELSE Reference
       /\ UNCHANGED <<selected, hostResult, frozen, writes, alias>>
Finish == done /\ UNCHANGED vars
Spec == Init /\ [][Run \/ Finish]_vars /\ WF_vars(Run)
Parity == done => result = Reference
EventuallyDone == <>done
=============================================================================
