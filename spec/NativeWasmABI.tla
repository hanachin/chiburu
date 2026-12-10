---------------------------- MODULE NativeWasmABI ----------------------------
EXTENDS Naturals, Sequences, NativeWasmData
CONSTANT Bug
VARIABLES index, sameOutput, singleUse, closedImports, done
vars == <<index, sameOutput, singleUse, closedImports, done>>
Init == /\ index = 1 /\ sameOutput = TRUE /\ singleUse = TRUE
        /\ closedImports = TRUE /\ done = FALSE
Row == LET r == Observations[index]
       IN CASE Bug = "output" -> [r EXCEPT !.nativeBytes = "incorrect"]
            [] Bug = "reuse" -> [r EXCEPT !.secondStatus = 0]
            [] Bug = "fallback" -> [r EXCEPT !.imports = 1]
            [] OTHER -> r
Step == /\ ~done
        /\ sameOutput' = (sameOutput /\ Row.nativeStatus = Row.referenceStatus
                           /\ Row.nativeBytes = Row.referenceBytes)
        /\ singleUse' = (singleUse /\ Row.secondStatus = 1 /\ Row.secondLength = 0)
        /\ closedImports' = (closedImports /\ Row.imports = 0)
        /\ done' = (index = Len(Observations))
        /\ index' = index + 1
Finish == done /\ UNCHANGED vars
Next == Step \/ Finish
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
OutputParity == sameOutput
SingleCallContract == singleUse
NoFallbackImports == closedImports
EventuallyChecked == <>done
=============================================================================
