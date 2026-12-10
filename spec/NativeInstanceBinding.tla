---- MODULE NativeInstanceBinding ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES input, phase, admitted, returned, fields, aliasRead
Vars == <<input, phase, admitted, returned, fields, aliasRead>>
NormalOrder(arm, diverges) == IF arm = 2 /\ diverges THEN <<"other", "value">> ELSE <<"value", "other">>
Init ==
    /\ input \in [arm: 1..2, writable: BOOLEAN, sameState: BOOLEAN, diverges: BOOLEAN,
                  represented: BOOLEAN, abrupt: BOOLEAN, resultKind: {"stored", "constant", "varying"}]
    /\ phase = "entry" /\ admitted = FALSE
    /\ returned = 0 /\ fields = <<0, 0, <<>>>> /\ aliasRead = fields
Admissible == input.writable /\ input.sameState /\ ~input.diverges /\ input.represented
Select ==
    /\ phase = "entry" /\ phase' = "source"
    /\ admitted' =
          /\ (input.writable \/ Fault = "ignore-frozen")
          /\ (input.sameState \/ Fault = "ignore-other-write")
          /\ (~input.diverges \/ Fault = "ignore-order")
          /\ (input.represented \/ Fault = "ignore-integer-range")
    /\ UNCHANGED <<input, returned, fields, aliasRead>>
ExpectedFields ==
    IF ~input.writable THEN <<0, 0, <<>>>>
    ELSE IF input.abrupt THEN <<input.arm, 0, <<"value">>>>
    ELSE <<input.arm, input.arm + 2, NormalOrder(input.arm, input.diverges)>>
ExpectedReturn ==
    IF input.abrupt \/ ~input.writable THEN -1
    ELSE CASE input.resultKind = "stored" -> input.arm
           [] input.resultKind = "constant" -> 5
           [] OTHER -> input.arm + 5
Source ==
    /\ phase = "source" /\ phase' = "resume"
    /\ fields' =
          CASE admitted /\ input.abrupt /\ Fault = "lose-abrupt-write" -> <<0, 0, <<>>>>
            [] admitted /\ ~input.abrupt /\ Fault = "swap-fields" ->
                  <<ExpectedFields[2], ExpectedFields[1], ExpectedFields[3]>>
            [] admitted /\ ~input.abrupt /\ Fault = "store-return" ->
                  <<ExpectedReturn, ExpectedFields[2], ExpectedFields[3]>>
            [] OTHER -> ExpectedFields
    /\ returned' = IF admitted /\ ~input.abrupt /\ Fault = "return-stored"
                   THEN ExpectedFields[1] ELSE ExpectedReturn
    /\ UNCHANGED <<input, admitted, aliasRead>>
Resume ==
    /\ phase = "resume" /\ phase' = "done"
    /\ aliasRead' = IF admitted /\ Fault = "lose-alias" THEN <<0, 0, <<>>>> ELSE fields
    /\ UNCHANGED <<input, admitted, returned, fields>>
Next == Select \/ Source \/ Resume \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ (admitted => Admissible)
          /\ (phase = "done" =>
                returned = ExpectedReturn /\ fields = ExpectedFields /\ aliasRead = ExpectedFields)
EventuallyDone == <>(phase = "done")
====
