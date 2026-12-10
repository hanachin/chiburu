--------------------------- MODULE NativeEffects ---------------------------
EXTENDS Naturals, Sequences, NativeEffectsData
CONSTANT Bug
VARIABLES index, sameResult, sameCalls, singleUse, done
vars == <<index, sameResult, sameCalls, singleUse, done>>
Init == /\ index = 1 /\ sameResult = TRUE /\ sameCalls = TRUE
        /\ singleUse = TRUE /\ done = FALSE
Row == LET r == Observations[index]
       IN CASE Bug = "result" -> [r EXCEPT !.nativeResult = "incorrect"]
            [] Bug = "order" -> [r EXCEPT !.nativeCalls = "reordered"]
            [] Bug = "repeat" -> [r EXCEPT !.secondCalls = @ + 1]
            [] OTHER -> r
Step == /\ ~done
        /\ sameResult' = (sameResult /\ Row.nativeResult = Row.referenceResult)
        /\ sameCalls' = (sameCalls /\ Row.nativeCalls = Row.referenceCalls)
        /\ singleUse' = (singleUse /\ Row.firstCalls = Row.secondCalls
                            /\ Row.secondStatus = 1 /\ Row.secondLength = 0)
        /\ done' = (index = Len(Observations)) /\ index' = index + 1
Finish == done /\ UNCHANGED vars
Next == Step \/ Finish
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
OutputParity == sameResult
EffectOrder == sameCalls
SingleCallEffects == singleUse
EventuallyChecked == <>done
=============================================================================
